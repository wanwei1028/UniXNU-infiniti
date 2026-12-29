// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "system_surface_fixture.hpp"
#import "../xMetalIOSurface.h"
#include "../System/ExportVM.hpp"
#import "../xMetalRender.h"
#import "../xMetal4.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include "../NativeAdrenoFlexABI.hpp"
#include "../NativeImage.hpp"
#include "../NativeRenderScope.hpp"
#include "texture_cpu_contract.hpp"
#include "../OwnedSurface.hpp"
#include "A840Context.hpp"
#include <algorithm>
#include <array>
#include <string>
#include <thread>
#include <sys/mman.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
#if defined(XMETAL_FDL) && !defined(XMETAL_DRIVER_BUNDLE)
extern "C" bool xMetalTestTailPageBounds(uintptr_t base, size_t bytes, size_t granule, size_t *alignedOut);
#endif
@interface xMetalCommandBuffer (FailureStageTest)
- (const char *)failureStage;
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
@interface xMetalDevice (SystemSurfaceTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (Session *)session;
@end
@interface xMetalLinearScanoutTestDevice : xMetalDevice
@end
@implementation xMetalLinearScanoutTestDevice
- (BOOL)xMetalDpuUbwcDisabled { return YES; }
@end
@protocol SurfaceDisplayFramebuffer
- (void)setFramebufferOnly:(BOOL)value;
- (void)setRotation:(NSUInteger)value;
- (NSUInteger)rotation;
- (void)setIsDrawable:(BOOL)value;
@end

@interface StagedDrawable : NSObject <MTLDrawable>
@property(nonatomic, copy) dispatch_block_t onPresent;
@end
@implementation StagedDrawable
- (void)present { _onPresent(); }
- (void)presentAtTime:(CFTimeInterval)t { (void)t; CHECK(false); }
- (void)presentAfterMinimumDuration:(CFTimeInterval)t { (void)t; CHECK(false); }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { (void)handler; CHECK(false); }
- (CFTimeInterval)presentedTime { CHECK(false); return 0; }
- (NSUInteger)drawableID { return uintptr_t((__bridge void *)self); }
@end

namespace {
constexpr size_t w = 61, h = 64, stride = 256, extent = stride * h;
constexpr size_t springHeight = 297;
constexpr uint64_t imported = UINT64_C(0x100000044);
struct Log {
    Events events{};
    unsigned imports = 0, maps = 0, frees = 0, inspections = 0, refusals = 0;
    unsigned compImports = 0, compMaps = 0, compFrees = 0;
    unsigned dpuqCalls = 0, ubwcCalls = 0, mirrorCopies = 0;
    bool allowStandaloneMirror = false;
    bool inspectStaging = false;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t leave = dispatch_semaphore_create(0);
    void wait(dispatch_semaphore_t s) { CHECK(!dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 10000000000))); }
};

// Inspect the real packet stream, address provenance and lifetimes. No GPU
// is opened here and no pixel or instruction is simulated.
struct Transport final : Channel {
    Log &log;
    HostChannel host;
    IOSurfaceRef image;
    std::string mode;
    uint64_t gpu = 0, linear = 0, stagedExtent = 0;
    uint64_t importHandle = imported;
    uint64_t compHandle = 0, compGpu = 0;
    size_t compBytes = 0;
    bool active = false, collide = false, wc = false;
    bool ubwcTest() const { return mode.compare(0, 5, "ubwc-") == 0; }
    explicit Transport(Log &l, IOSurfaceRef s, std::string kind)
        : log(l), host(l.events), image(s), mode(std::move(kind))
    {
        host.params.max_bo_bytes = IOSurfaceGetPixelFormat(image) == 0x52476841 ? 32u << 20 : 16u << 20;
        host.device.va_size = 48u << 20;
        host.params.flags |= NativeAdrenoParamsImportRwCoherent;
        wc = mode.compare(0, 3, "wc-") == 0;
        if (wc) mode.erase(0, 3);
        if (mode == "server" || mode == "staged-source" || mode == "staged-server" ||
            mode == "staged-server-timeout" || wc)
            host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        if (mode == "no-probe") host.params.flags &= ~NativeAdrenoParamsImportUncachedProbe;
        if (mode == "missing") host.params.flags &= ~NativeAdrenoParamsHostImport;
        if (mode == "narrow") host.params.max_bo_bytes = 4096;
        if (mode == "cpu-draw" || mode == "cpu-timeout") host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        host.zeroFence = mode == "zero-fence";
        host.allowBatch = ubwcTest();
    }
    bool concurrentWait() const override { return ubwcTest() || mode == "async" || mode == "staged-async" || mode == "renew" || mode == "publication"; }
    bool hardwareFifo() const override { return ubwcTest(); }
    bool mergeHardwareSegments() const override { return ubwcTest(); }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override
    {
        auto result = host.map(t, a, n);
        if (!result && collide) *a = IOSurfaceGetBaseAddress(image);
        return result;
    }
    IOReturn unmap(uint32_t t, void *a) override
    {
        return host.unmap(t, a == IOSurfaceGetBaseAddress(image) ? host.bo(t).data : a);
    }
    IOReturn close() override
    {
        if (active) CHECK(IOSurfaceGetUseCount(image) > 0);
        return host.close();
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        auto read = [&](auto &v) { CHECK(in && n == sizeof(v)); std::memcpy(&v, in, n); };
        auto send = [&](auto v) { CHECK(out && bytes == sizeof(v)); std::memcpy(out, &v, bytes); };
        if (method == NativeAdrenoMethodSetMetadata) {
            NativeAdrenoAbiMetadata v{}; read(v);
            CHECK(!out && !bytes);
            if (ubwcTest()) {
                if (v.bytes == 4 && !std::memcmp(v.text, "DPUQ", 4)) {
                    CHECK(v.handle == importHandle);
                    ++log.dpuqCalls;
                    if (mode == "ubwc-unknown" || (mode == "ubwc-wake" && log.dpuqCalls == 1))
                        return kIOReturnUnsupported;
                    return mode == "ubwc-notfound" || (mode == "ubwc-late" && log.dpuqCalls == 1)
                        ? kIOReturnNotFound : kIOReturnSuccess;
                }
                if (v.bytes == 28 && !std::memcmp(v.text, "UBW5", 4)) {
                    uint64_t pairHandle = 0;
                    uint32_t meta[4]{};
                    std::memcpy(&pairHandle, v.text + 4, sizeof(pairHandle));
                    std::memcpy(meta, v.text + 12, sizeof(meta));
                    CHECK(v.handle == importHandle && compHandle && pairHandle == compHandle);
                    CHECK(meta[0] == 0x16000u && meta[1] == 5120u && meta[2] == 128u && meta[3] == 0xDAE000u);
                    ++log.ubwcCalls;
                    return mode == "ubwc-pair-fail" ? kIOReturnUnsupported : kIOReturnSuccess;
                }
                return kIOReturnBadArgument;
            }
            return kIOReturnUnsupported;
        }
        if (method == NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport v{}; read(v);
            if (ubwcTest() && active) {
                CHECK(!compHandle && v.bytes == 0xDAE000u && v.address && !(v.address & 4095));
                const auto *flags = reinterpret_cast<const uint8_t *>(v.address);
                CHECK(std::all_of(flags, flags + 0x16000u, [](uint8_t b) { return b == 0xFFu; }));
                compHandle = importHandle + 0x100u;
                compBytes = v.bytes;
                ++log.compImports;
                send(NativeAdrenoAbiBoAllocReply{compHandle});
                return kIOReturnSuccess;
            }
            CHECK(!active && !gpu && v.bytes == IOSurfaceGetAllocSize(image) &&
                  v.address == uintptr_t(IOSurfaceGetBaseAddress(image)));
            CHECK(IOSurfaceIsInUse(image) && IOSurfaceGetUseCount(image) >= 1);
            ++log.imports;
            if (mode == "denied") return kIOReturnNotPermitted;
            if (mode == "import-unsupported") return kIOReturnUnsupported;
            if (mode == "import-oom") return kIOReturnNoMemory;
            active = true;
            if (mode == "short") return kIOReturnUnderrun;
            if (mode == "io") return kIOReturnIOError;
            if (mode == "renew") ++importHandle;
            send(NativeAdrenoAbiBoAllocReply{mode == "zero" ? 0 : mode == "duplicate" ? 1 : importHandle});
            if (mode == "partial") return kIOReturnBadArgument;
            return kIOReturnSuccess;
        }
        if (method == NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap v{}; read(v);
            if (compHandle && v.handle == compHandle) {
                CHECK(!compGpu && v.permissions == 3 && v.writeback == 0 && v.shareability == 2 &&
                      v.reserved == xmetal::driver::abi::MapRequireWriteCombinedImport);
                CHECK(v.iova >= host.device.va_start && !(v.iova & 4095) &&
                      v.iova + compBytes <= host.device.va_start + host.device.va_size);
                CHECK(!gpu || v.iova + compBytes <= gpu || gpu + IOSurfaceGetAllocSize(image) <= v.iova);
                for (const auto &pair : host.bos) {
                    const auto &b = pair.second;
                    CHECK(v.iova + compBytes <= b.va || b.va + b.bytes <= v.iova);
                }
                compGpu = v.iova;
                ++log.compMaps;
                send(NativeAdrenoAbiBoMapReply{compGpu});
                return kIOReturnSuccess;
            }
            if (v.handle == importHandle) {
                CHECK(active && !gpu && v.permissions == 3);
                const auto surfaceCache = IOSurfaceGetCacheMode(image);
                const bool expectExactWc = wc && surfaceCache == kIOSurfaceMapWriteCombineCache;
                const bool expectUncached = surfaceCache == kIOMapRealTimeCache ||
                    (!wc && surfaceCache == kIOSurfaceMapWriteCombineCache);
                if (expectExactWc) {
                    CHECK(v.writeback == 0 && v.shareability == 2 &&
                          v.reserved == xmetal::driver::abi::MapRequireWriteCombinedImport);
                } else if (expectUncached) {
                    CHECK(v.writeback == 0 && v.shareability == 2 &&
                          v.reserved == NativeAdrenoMapFlagRequireUncached);
                } else {
                    CHECK(v.writeback == 1 && v.shareability == 3 &&
                          v.reserved == xmetal::driver::abi::MapRequireWritableCoherentImport);
                }
                CHECK(v.iova >= host.device.va_start && !(v.iova & 4095) &&
                      v.iova + IOSurfaceGetAllocSize(image) <= host.device.va_start + host.device.va_size);
                ++log.maps;
                if (mode == "renew" && log.maps == 2) return kIOReturnUnsupported;
                for (const auto &pair : host.bos) {
                    const auto &b = pair.second;
                    CHECK(v.iova + IOSurfaceGetAllocSize(image) <= b.va || b.va + b.bytes <= v.iova);
                }
                if (mode == "not-wc" || mode == "not-server" || mode == "staged-refused")
                    return kIOReturnUnsupported;
                if (mode == "old" || mode == "readonly" || mode == "map-free") return kIOReturnBadArgument;
                gpu = v.iova;
                send(NativeAdrenoAbiBoMapReply{gpu + (mode == "wrong" ? 4096 : 0)});
                return kIOReturnSuccess;
            }
            // The staging BO may be smaller than the padded host IOSurface.
            const auto gpuBytes = stagedExtent ? stagedExtent : IOSurfaceGetAllocSize(image);
            if (gpu) CHECK(v.iova + host.bo(v.handle).bytes <= gpu || gpu + gpuBytes <= v.iova);
        }
        if (method == NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree v{}; read(v);
            if (compHandle && v.handle == compHandle) {
                CHECK(!host.busy && !bytes);
                ++log.compFrees;
                compHandle = 0;
                compGpu = 0;
                compBytes = 0;
                return kIOReturnSuccess;
            }
            if (v.handle == importHandle) {
                CHECK(!host.busy && active && !bytes && IOSurfaceGetUseCount(image) >= 1);
                if (mode == "free" || mode == "map-free") return kIOReturnIOError;
                ++log.frees;
                active = false;
                gpu = 0;
                return kIOReturnSuccess;
            }
        }
        if (mode == "cpu-draw" || mode == "cpu-timeout") {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && !active && !gpu && !bytes && host.ib.bytes == (sm8850gpu::context::prefixWords + 455) * 4);
            ++log.events.waits;
            if (mode == "cpu-timeout") return kIOReturnTimeout;
            host.busy = false;
            return kIOReturnSuccess;
        }
        const bool staged = mode.compare(0,6,"staged") == 0;
        if (method == NativeAdrenoMethodSubmit) {
            CHECK(active == !staged && gpu && IOSurfaceGetUseCount(image) == 1);
            if (mode == "submit") return kIOReturnIOError;
            if (mode == "renew" && ((log.maps == 1 && log.inspections) || log.maps == 3 ||
                (log.maps == 4 && log.inspections == 2) || log.maps == 5)) {
                ++log.refusals;
                return kIOReturnUnsupported;
            }
        }
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);

        NativeAdrenoAbiWaitFence v{}; read(v);
        CHECK(host.busy && v.fence == log.events.submissions && !bytes);
        CHECK(active == !staged && gpu && (!log.frees || mode == "renew" || mode == "sample" ||
              mode == "staged-refused") && IOSurfaceGetUseCount(image) == 1);
        if (concurrentWait()) CHECK(v.timeout_ns >= 1000 && v.timeout_ns <= 1000000000);
        else CHECK(v.timeout_ns == 1000000000);
        const auto &ib = host.ib;
        if (ubwcTest()) {
            bool wroteAnchor = false, mirror = false;
            for (unsigned i = 0; i < host.batch.buffer_count; ++i) {
                const auto &cmd = host.batch.buffers[i];
                const auto *begin = reinterpret_cast<const uint32_t *>(host.translate(cmd.iova, cmd.bytes, 1));
                const auto *end = begin + cmd.bytes / sizeof(uint32_t);
                auto hasAddress = [&](uint64_t address) {
                    const uint32_t pair[]{uint32_t(address), uint32_t(address >> 32)};
                    return std::search(begin, end, std::begin(pair), std::end(pair)) != end;
                };
                if (compGpu && hasAddress(compGpu + 0x16000u)) {
                    CHECK((wroteAnchor || log.allowStandaloneMirror) && hasAddress(gpu) && hasAddress(compGpu));
                    mirror = true;
                } else wroteAnchor |= hasAddress(gpu);
            }
            CHECK(wroteAnchor || (mirror && log.allowStandaloneMirror));
            log.mirrorCopies += mirror;
            ++log.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        if (mode == "staged-source") {
            CHECK(ib.bytes == 28 && ib.iova == host.bo(ib.handle).va);
            const auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            const auto pixel = IOSurfaceGetBytesPerElement(image);
            const auto copyBytes = std::min<size_t>(256, IOSurfaceGetWidth(image) * pixel);
            CHECK(p[0] == 0x70758005 && p[1] == copyBytes / 4 && p[6] == 0x70928000);
            const auto src = uint64_t(p[2]) | (uint64_t(p[3]) << 32);
            const auto dst = uint64_t(p[4]) | (uint64_t(p[5]) << 32);
            const auto align = std::max<size_t>(64, pixel * 16);
            const auto pitch = (IOSurfaceGetBytesPerRow(image) + align - 1) & ~(align - 1);
            CHECK(src == gpu + pitch*(IOSurfaceGetHeight(image)-1) && dst == linear);
            CHECK(host.translate(src,copyBytes,3) && host.translate(dst,copyBytes,3));
            host.replay(ib);
            ++log.inspections;
        }
        if (mode == "async" || (staged && ib.bytes == 28)) {
            ++log.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (mode == "sample" || mode == "publication") {
            CHECK(active && gpu && ib.bytes > 0 && IOSurfaceGetUseCount(image) == 1);
            ++log.inspections;
            ++log.events.waits;
            dispatch_semaphore_signal(log.entered);
            log.wait(log.leave);
            host.busy = false;
            return kIOReturnSuccess;
        }
        if (mode == "buffer-read" || mode == "buffer-write") {
            CHECK(ib.bytes == 28 && ib.iova == host.bo(ib.handle).va);
            auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            CHECK(p[0] == 0x70758005 && p[1] == 64 && p[6] == 0x70928000);
            auto src = uint64_t(p[2]) | (uint64_t(p[3]) << 32);
            auto dst = uint64_t(p[4]) | (uint64_t(p[5]) << 32);
            if (mode == "buffer-write") std::swap(src, dst);
            CHECK(src == gpu + extent - 256 && dst == linear + 64 && host.translate(dst, 256, 3));
            ++log.inspections;
            ++log.events.waits;
            dispatch_semaphore_signal(log.entered);
            log.wait(log.leave);
            host.busy = false;
            return kIOReturnSuccess;
        }
        if (log.inspectStaging) {
            CHECK(staged && ib.bytes>0 && stagedExtent);
            ++log.inspections;
            ++log.events.waits;
            dispatch_semaphore_signal(log.entered);
            log.wait(log.leave);
            host.busy=false;
            return kIOReturnSuccess;
        }
        const auto pixel = IOSurfaceGetPixelFormat(image);
        CHECK(ib.bytes == (sm8850gpu::context::prefixWords + (pixel == 0x4c413038 ? 252 : 455)) * 4);
        const auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
        const auto &prefix = sm8850gpu::context::prefix;
        CHECK(std::equal(prefix.begin(), prefix.end(), p));
        const auto *end = p + ib.bytes / 4;
        const uint32_t format = pixel == 0x52476841 ? 0x62 : pixel == 0x6c313072 ? 0x2037 :
                                pixel == 0x4c413038 ? 0x0f : 0x2030;
        size_t pitch = IOSurfaceGetBytesPerRow(image);
        if (staged) {
            // The host may omit bytes-per-element. The Metal format still
            // determines the GPU's 16-texel row alignment.
            const size_t align = pixel == 0x52476841 ? 128 : pixel == 0x4c413038 ? 32 : 64;
            pitch = (pitch + align - 1) & ~(align - 1);
        }
        const size_t rows = (IOSurfaceGetHeight(image) + 3) & ~size_t(3);
        const size_t layer = (pitch * rows + 4095) & ~size_t(4095);
        const uint32_t mrt[] = {format, uint32_t(pitch / 64), uint32_t(layer / 64), uint32_t(gpu), uint32_t(gpu >> 32), 0};
        CHECK(std::search(p, end, std::begin(mrt), std::end(mrt)) != end);
        ++log.inspections;
        ++log.events.waits;
        dispatch_semaphore_signal(log.entered);
        log.wait(log.leave);
        if (mode == "timeout" || mode == "staged-timeout" || mode == "staged-server-timeout") return kIOReturnTimeout;
        host.busy = false;
        host.faults += mode == "fault";
        host.suspends += mode == "suspend";
        return kIOReturnSuccess;
    }
};

xMetalDevice *open(Log &log, IOSurfaceRef s, std::string mode = "ok", Transport **transport = nullptr)
{
    auto ch = std::make_unique<Transport>(log, s, mode);
    if (transport) *transport = ch.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session));
    if (mode == "ubwc-disabled")
        return [[xMetalLinearScanoutTestDevice alloc] initWithSession:std::move(session)];
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}
xMetalTexture *bindImage(xMetalDevice *dev, IOSurfaceRef image, bool wc = false)
{
    auto d = targetDescriptor(IOSurfaceGetWidth(image), IOSurfaceGetHeight(image));
    if (IOSurfaceGetPixelFormat(image) == 0x6c313072) {
        d.pixelFormat = MTLPixelFormatBGR10A2Unorm;
        d.usage |= MTLTextureUsageShaderRead;
    }
    if (wc) d.cpuCacheMode = MTLCPUCacheModeWriteCombined;
    return [dev newTextureWithDescriptor:d iosurface:image plane:0];
}

template <class F> void mustReject(F operation, NSExceptionName name = NSInvalidArgumentException)
{
    @try { operation(); }
    @catch (NSException *error) { CHECK([error.name isEqualToString:name]); return; }
    CHECK(false);
}

void viewBounds(xMetalDevice *dev, void *importedBytes)
{
    const auto before = dev.currentAllocatedSize;
    constexpr size_t length = 72;
    auto b = [dev newBufferWithLength:length options:0];
    auto d = targetDescriptor(3, 4);
    d.usage = MTLTextureUsageUnknown;
    auto view = [b newTextureWithDescriptor:d offset:8 bytesPerRow:16];
    CHECK(view && view.rootResource == b && view.buffer == b && view.bufferOffset == 8);
    CHECK(dev.currentAllocatedSize == before + b.allocatedSize);
    CHECK(![b newTextureWithDescriptor:d offset:12 bytesPerRow:16]);
    auto *address = static_cast<uint8_t *>(b.contents);
    std::memset(address, 0x63, length);
    auto separate = [dev newBufferWithLength:20 options:0];
    auto *caller = static_cast<uint8_t *>(separate.contents);
    std::memset(caller, 0x34, 20);
    auto corners = MTLRegionMake2D(1, 2, 2, 2);
    auto invalid = [&](void *p) {
        mustReject([&]{ [view replaceRegion:corners mipmapLevel:0 withBytes:p bytesPerRow:12]; });
        mustReject([&]{ [view getBytes:p bytesPerRow:12 fromRegion:corners mipmapLevel:0]; });
    };
    invalid(address);
    invalid(address+length-20);
    invalid(caller+1);
    invalid(importedBytes);
    auto edge = MTLRegionMake2D(2,3,1,1);
    // Even a disjoint prefix before the first texel aliases this view's BO.
    mustReject([&]{ [view getBytes:address bytesPerRow:0 fromRegion:edge mipmapLevel:0]; });
    mustReject([&]{ [view replaceRegion:edge mipmapLevel:0 withBytes:address bytesPerRow:0]; });
    mustReject([&]{ [view getBytes:caller bytesPerRow:0 fromRegion:MTLRegionMake2D(3,3,1,1) mipmapLevel:0]; });
    mustReject([&]{ [view replaceRegion:MTLRegionMake2D(0,4,1,1) mipmapLevel:0 withBytes:caller bytesPerRow:0]; });
    CHECK(std::all_of(address,address+length,[](uint8_t x){ return x == 0x63; }));
    CHECK(std::all_of(caller,caller+20,[](uint8_t x){ return x == 0x34; }));
    [view replaceRegion:corners mipmapLevel:0 withBytes:caller bytesPerRow:12];
    std::memset(caller, 0x7b, 20);
    [view getBytes:caller bytesPerRow:12 fromRegion:corners mipmapLevel:0];
    for (size_t i = 0; i < 20; ++i)
        CHECK(caller[i] == (i >= 8 && i < 12 ? 0x7b : 0x34));
    for (size_t i = 0; i < length; ++i)
        CHECK(address[i] == ((i >= 44 && i < 52) || (i >= 60 && i < 68) ? 0x34 : 0x63));
}

void cpuTransfers(IOSurfaceRef surface, bool wc)
{
    Log log, second;
    auto dev = open(log, surface, wc ? "wc-ok" : "ok");
    Transport *wire = nullptr;
    auto other = open(second, surface, "ok", &wire);
    if (!wc) {
        texture_test::owned(dev);
        texture_test::bufferViews(dev);
    }
    @autoreleasepool {
        auto d = targetDescriptor(w, h);
        auto owned = [other newTextureWithDescriptor:d];
        MTLTextureDescriptor *importDescriptor = [d copy];
        if (wc) importDescriptor.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        auto importedImage = [dev newTextureWithDescriptor:importDescriptor iosurface:surface plane:0 slice:0];
        CHECK(importedImage.iosurface == surface && !importedImage.iosurfacePlane);
        CHECK(!bindImage(dev, surface, wc) && !bindImage(other, surface, wc));
        CHECK(owned && importedImage && !owned.rootResource && !importedImage.rootResource);
        auto importedView = [importedImage newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
        CHECK(importedView && importedView.parentTexture == importedImage &&
              importedView.iosurface == surface && importedView.backing == importedImage.backing &&
              importedView.cpuCacheMode == importedImage.cpuCacheMode &&
              IOSurfaceGetUseCount(surface) == 1 && log.imports == 1 && !log.frees);
        CHECK(!owned.firstMipmapInTail && !importedImage.firstMipmapInTail);
        if (@available(macOS 27.0, *)) CHECK(owned.minLOD == 0 && importedImage.minLOD == 0);
        auto buffer = [other newBufferWithLength:16 options:0];
        CHECK(buffer && !buffer.heap && !buffer.heapOffset && !buffer.isAliasable);
        auto raw = static_cast<uint8_t *>(buffer.contents);
        auto mapped = static_cast<uint8_t *>(IOSurfaceGetBaseAddress(surface));
        auto storage = static_cast<uint8_t *>(owned.backing->contents());
        CHECK(raw && mapped && storage && !importedImage.backing->contents());
        const auto seed = IOSurfaceGetSeed(surface);
        const auto small = MTLRegionMake2D(w-2, h-2, 2, 2);
        @autoreleasepool { viewBounds(other, mapped); }
        // Raw caller pointers may never be an alternate entry to a live
        // surface, even through an unrelated device in the same process.
        for (auto p : {mapped, mapped+extent-16, storage, storage+extent-16, raw+1}) {
            mustReject([&]{ [owned getBytes:p bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
            mustReject([&]{ [owned replaceRegion:small mipmapLevel:0 withBytes:p bytesPerRow:8]; });
        }
        // A faulty secondary transport reports the live import's CPU
        // address for an unrelated BO. No transfer may touch that range.
        wire->collide = true;
        auto collision = [other newTextureWithDescriptor:d];
        CHECK(collision && collision.backing->contents() == mapped);
        wire->collide = false;
        mustReject([&]{ [collision getBytes:raw bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
        mustReject([&]{ [collision replaceRegion:small mipmapLevel:0 withBytes:raw bytesPerRow:8]; });
        auto empty = importedImage.backing->contents();
        mustReject([&]{ [owned getBytes:empty bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
        mustReject([&]{ [owned replaceRegion:small mipmapLevel:0 withBytes:empty bytesPerRow:8]; });
        CHECK(seed == IOSurfaceGetSeed(surface));
        if (wc) {
            std::memset(raw, 0xc4, 16);
            mustReject([&]{ [importedImage replaceRegion:small mipmapLevel:0 withBytes:raw bytesPerRow:8]; });
            mustReject([&]{ [importedImage getBytes:raw bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
            mustReject([&]{ [importedView getBytes:raw bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
            CHECK(std::all_of(raw,raw+16,[](uint8_t x){ return x == 0xc4; }));
            CHECK(seed == IOSurfaceGetSeed(surface));
        } else {
            CHECK(!IOSurfaceLock(surface, 0, nullptr));
            std::memset(mapped, 0x31, extent);
            CHECK(!IOSurfaceUnlock(surface, 0, nullptr));
            const auto before = IOSurfaceGetSeed(surface);
            texture_test::shared(importedImage, d);
            uint8_t a[16]{}, b[16]{};
            [importedImage getBytes:a bytesPerRow:8 fromRegion:small mipmapLevel:0];
            [importedView getBytes:b bytesPerRow:8 fromRegion:small mipmapLevel:0];
            CHECK(!std::memcmp(a, b, sizeof(a)));
            CHECK(IOSurfaceGetSeed(surface) == uint32_t(before+3));
            CHECK(!IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr));
            for (size_t y = 0; y < h; ++y) {
                CHECK(mapped[y * stride] == 0x93);
                for (size_t i = w * 4; i < stride; ++i) CHECK(mapped[y * stride+i] == 0x31);
            }
            CHECK(mapped[(h-1)*stride+(w-1)*4] == 0x40);
            CHECK(!IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr));
            mustReject([&]{ [importedImage getBytes:mapped bytesPerRow:8 fromRegion:small mipmapLevel:0]; });
            CHECK(IOSurfaceGetSeed(surface) == uint32_t(before+3));
        }
        CHECK(IOSurfaceGetUseCount(surface) == 1 && log.imports == 1 && !log.frees);
        std::memset(storage, 0x8b, extent);
        std::memset(raw, 0x51, 16);
        auto reject = [&](MTLRegion region, NSUInteger row, NSUInteger level = 0, NSUInteger slice = 0,
                          NSUInteger image = 0) {
            mustReject([&]{ [owned replaceRegion:region mipmapLevel:level slice:slice withBytes:raw
                                      bytesPerRow:row bytesPerImage:image]; });
            mustReject([&]{ [owned getBytes:raw bytesPerRow:row bytesPerImage:image fromRegion:region
                               mipmapLevel:level slice:slice]; });
        };
        for (const auto region : {MTLRegionMake2D(w-1,0,2,1), MTLRegionMake2D(0,h-1,1,2),
              MTLRegionMake2D(NSUIntegerMax,0,2,1), MTLRegionMake2D(0,0,NSUIntegerMax,1),
              MTLRegionMake2D(0,0,1,NSUIntegerMax), MTLRegionMake2D(0,0,1,0),
              MTLRegionMake2D(0,0,0,1), MTLRegionMake3D(0,0,1,2,2,1), MTLRegionMake3D(0,0,0,2,2,0),
              MTLRegionMake3D(0,0,0,2,2,2)}) reject(region,8);
        reject(small,8,1);
        reject(small,8,0,1);
        reject(small,8,0,0,12);
        reject(small,8,0,0,18);
        reject(small,8,0,0,NSUIntegerMax);
        reject(small,0);
        reject(small,4);
        reject(small,9);
        reject(small,NSUIntegerMax);
        reject(small,NSUIntegerMax-3);
        const auto single = MTLRegionMake2D(0,0,1,1);
        mustReject([&]{ [owned replaceRegion:single mipmapLevel:0 withBytes:raw bytesPerRow:32767ul*4]; });
        mustReject([&]{ [owned getBytes:raw bytesPerRow:INT32_MAX*4ul fromRegion:single mipmapLevel:0]; });
        CHECK(std::all_of(storage,storage+extent,[](uint8_t x){ return x == 0x8b; }));
        CHECK(std::all_of(raw,raw+16,[](uint8_t x){ return x == 0x51; }));
        [owned replaceRegion:small mipmapLevel:0 withBytes:raw bytesPerRow:8];
        std::memset(raw, 0, 16);
        [owned getBytes:raw bytesPerRow:8 fromRegion:small mipmapLevel:0];
        CHECK(std::all_of(raw,raw+16,[](uint8_t x){ return x == 0x51; }));
        for (size_t y = 0; y < h; ++y)
            for (size_t i = 0; i < stride; ++i)
                CHECK(storage[y*stride+i] == (y >= h-2 && i >= (w-2)*4 && i < w*4 ? 0x51 : 0x8b));
        uint8_t src2d[16], dst2d[16];
        for (size_t i = 0; i < sizeof(src2d); ++i) src2d[i] = uint8_t(0x40 + i);
        for (NSUInteger bpi : {NSUInteger(16), NSUInteger(32)}) {
            std::memset(dst2d, 0, sizeof(dst2d));
            [owned replaceRegion:small mipmapLevel:0 slice:0 withBytes:src2d bytesPerRow:8 bytesPerImage:bpi];
            [owned getBytes:dst2d bytesPerRow:8 bytesPerImage:bpi fromRegion:small mipmapLevel:0 slice:0];
            CHECK(!std::memcmp(src2d, dst2d, sizeof(src2d)));
        }
    }
    CHECK(!dev.session->close() && !other.session->close());
    CHECK(!IOSurfaceGetUseCount(surface) && log.frees == 1);
    CHECK(!log.events.submissions && !second.events.submissions);
    std::printf("PASS CPU region bounds and %s import\n",wc ? "WC exclusion" : "coherent");
}

void rejectUnproven(IOSurfaceRef s)
{
    for (const std::string mode : {"wc-no-probe", "wc-not-server", "wc-old", "wc-readonly", "wc-not-wc", "wc-wrong"}) {
        Log log;
        auto dev = open(log, s, mode);
        CHECK(!bindImage(dev,s) && !log.imports);
        CHECK(!bindImage(dev,s,true) && !dev.currentAllocatedSize && !IOSurfaceGetUseCount(s));
        const unsigned attempts = mode != "wc-no-probe";
        CHECK(log.imports == attempts && log.maps == attempts && log.frees == attempts);
        CHECK(!dev.session->close());
    }
}

void negative(IOSurfaceRef s)
{
    Log log;
    auto dev = open(log, s);
    auto d = targetDescriptor(w, h);
    CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:1]);
    CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:1 slice:0]);
    CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0 slice:1]);
    CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0 slice:NSUIntegerMax]);
    CHECK(!log.imports && !IOSurfaceGetUseCount(s));
    auto bad = [&](void (^change)(MTLTextureDescriptor *)) {
        MTLTextureDescriptor *copy = [d copy];
        change(copy);
        CHECK(![dev newTextureWithDescriptor:copy iosurface:s plane:0]);
        CHECK(![dev newTextureWithDescriptor:copy iosurface:s plane:0 slice:0]);
    };
    bad(^(MTLTextureDescriptor *t) { t.textureType = MTLTextureType2DArray; });
    bad(^(MTLTextureDescriptor *t) { t.pixelFormat = MTLPixelFormatRGBA8Unorm; });
    bad(^(MTLTextureDescriptor *t) { t.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB; t.usage |= MTLTextureUsageShaderWrite; });
    bad(^(MTLTextureDescriptor *t) { t.usage = MTLTextureUsageUnknown; });
    bad(^(MTLTextureDescriptor *t) { t.depth = 2; });
    bad(^(MTLTextureDescriptor *t) { t.arrayLength = 2; });
    bad(^(MTLTextureDescriptor *t) { t.mipmapLevelCount = 2; });
    bad(^(MTLTextureDescriptor *t) { t.sampleCount = 4; });
    bad(^(MTLTextureDescriptor *t) { t.height = h - 1; });
    bad(^(MTLTextureDescriptor *t) { t.width = w + 1; });
    bad(^(MTLTextureDescriptor *t) { t.height = h + 1; });
    bad(^(MTLTextureDescriptor *t) { t.width = 16385; });
    bad(^(MTLTextureDescriptor *t) { t.storageMode = MTLStorageModePrivate; });
    bad(^(MTLTextureDescriptor *t) { t.cpuCacheMode = MTLCPUCacheModeWriteCombined; });
    bad(^(MTLTextureDescriptor *t) { t.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue,
        MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleAlpha); });
    for (auto image : {makeImage(w,h,stride,extent+4096,4096), makeImage(w,h,stride,extent+16384,16384),
                       makeImage(w,h,stride,extent+16384), makeImage(w,h,stride,extent,0,0x52474241),
                       makeImage(w,h,stride,extent,0,0x42475241,true), makeImage(w,h-1,stride,extent-256),
                       makeImage(1272,2772,5088,14103936)}) {
        CHECK(image && !bindImage(dev,image) && !IOSurfaceGetUseCount(image));
        CFRelease(image);
    }
    uint32_t previous = 0;
    CHECK(!IOSurfaceSetPurgeable(s, kIOSurfacePurgeableVolatile, &previous));
    CHECK(!bindImage(dev, s));
    CHECK(!IOSurfaceSetPurgeable(s, kIOSurfacePurgeableNonVolatile, &previous));
    CHECK(!log.imports && !dev.currentAllocatedSize && !IOSurfaceGetUseCount(s));
    CHECK(!dev.session->close());
    for (const char *mode : {"server", "missing", "narrow", "denied", "readonly", "wrong"}) {
        Log l;
        auto restricted = open(l, s, mode);
        CHECK(!bindImage(restricted, s) && !restricted.currentAllocatedSize && !IOSurfaceGetUseCount(s));
        std::string m = mode;
        CHECK(l.imports == (m == "denied" || m == "readonly" || m == "wrong"));
        CHECK(l.maps == (m == "readonly" || m == "wrong") && l.frees == l.maps);
        CHECK(!restricted.session->close());
    }
    @autoreleasepool {
        Log swLog;
        auto swDev = open(swLog, s);
        auto ro = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:w height:h mipmapped:NO];
        ro.storageMode = MTLStorageModeShared;
        ro.usage = MTLTextureUsageShaderRead;
        ro.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleGreen,
                                                   MTLTextureSwizzleBlue, MTLTextureSwizzleOne);
        auto swTex = [swDev newTextureWithDescriptor:ro iosurface:s plane:0];
        CHECK(swTex && swTex.swizzle.red == MTLTextureSwizzleZero && swTex.swizzle.alpha == MTLTextureSwizzleOne);
        swTex = nil;
        ro.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzle(0xff), MTLTextureSwizzleGreen,
                                                   MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha);
        CHECK(![swDev newTextureWithDescriptor:ro iosurface:s plane:0]);
        auto swRt = targetDescriptor(w, h);
        swRt.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
        swRt.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                     MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
        auto swRtTex = [swDev newTextureWithDescriptor:swRt iosurface:s plane:0];
        CHECK(swRtTex && swRtTex.swizzle.red == MTLTextureSwizzleBlue && swRtTex.usage == swRt.usage);
        swRtTex = nil;
        auto rwDesc = targetDescriptor(w, h);
        rwDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        auto rwTex = [swDev newTextureWithDescriptor:rwDesc iosurface:s plane:0];
        CHECK(rwTex && rwTex.usage == rwDesc.usage && rwTex.iosurface == s);
        rwTex = nil;
        auto utDesc = targetDescriptor(w, h);
        utDesc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        auto utTex = [swDev newTextureWithDescriptor:utDesc iosurface:s plane:0];
        CHECK(utTex && utTex.hazardTrackingMode == MTLHazardTrackingModeUntracked && utTex.iosurface == s);
        utTex = nil;
        CHECK(!swDev.session->close());
    }
}

void sharedBuffer(IOSurfaceRef s)
{
    for (auto reason : {"missing", "server", "narrow", "readonly", "wrong"}) {
        Log rejected;
        auto dev = open(rejected,s,reason);
        CHECK(![dev newBufferWithIOSurface:s] && !IOSurfaceGetUseCount(s));
        CHECK(!dev.currentAllocatedSize && rejected.imports == rejected.frees);
        CHECK(!dev.session->close() && rejected.events.queueCloses==1);
    }
    for (bool write : {false,true}) {
        Log log, second;
        Transport *transport = nullptr;
        auto dev = open(log,s,write ? "buffer-write" : "buffer-read", &transport);
        auto other = open(second,s);
        @autoreleasepool {
            auto cmd = [[dev newCommandQueue] commandBuffer];
            @autoreleasepool {
                auto importedBuffer = [dev newBufferWithIOSurface:s];
                CHECK(importedBuffer && importedBuffer.device == dev && importedBuffer.length == extent);
                CHECK(importedBuffer.contents == IOSurfaceGetBaseAddress(s) && importedBuffer.gpuAddress);
                CHECK(importedBuffer.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      importedBuffer.hazardTrackingMode == MTLHazardTrackingModeTracked);
                CHECK(dev.currentAllocatedSize == extent && !log.events.allocations);
                CHECK(![dev newBufferWithIOSurface:s] && !bindImage(dev,s));
                auto b = [dev newBufferWithLength:512 options:MTLResourceStorageModeShared];
                transport->linear = b.gpuAddress;
                auto e = [cmd blitCommandEncoder];
                if (write) [e copyFromBuffer:b sourceOffset:64 toBuffer:importedBuffer
                           destinationOffset:extent-256 size:256];
                else [e copyFromBuffer:importedBuffer sourceOffset:extent-256 toBuffer:b
                     destinationOffset:64 size:256];
                [e endEncoding];
                [cmd commit];
                log.wait(log.entered);
            }
            CHECK(![other newBufferWithIOSurface:s] && !bindImage(other,s) && !second.imports);
            CHECK(!log.frees && IOSurfaceGetUseCount(s) == 1);
            dispatch_semaphore_signal(log.leave);
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        }
        CHECK(!dev.session->close() && log.imports == 1 && log.maps == 1 && log.frees == 1);
        CHECK(!IOSurfaceGetUseCount(s) && log.inspections == 1);
        @autoreleasepool { CHECK(bindImage(other,s)); }
        CHECK(!other.session->close() && second.imports == 1 && second.frees == 1);
    }
    std::puts("PASS shared IOSurface buffer read/write packets, exclusion and retirement");
}

void layerView(IOSurfaceRef s)
{
    Log log;
    auto dev = open(log,s);
    @autoreleasepool {
        auto desc = targetDescriptor(w,h);
        desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                     MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        auto layer = [dev newTextureWithDescriptor:desc iosurface:s plane:0];
        CHECK(layer && layer.usage == desc.usage);
        auto srgb = [layer newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
        CHECK(srgb && srgb.iosurface == s && srgb.backing == layer.backing && srgb.parentTexture == layer);
        CHECK(log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);
        [srgb replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:"RGBA" bytesPerRow:4];
        char value[4]{};
        [layer getBytes:value bytesPerRow:4 fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0];
        CHECK(!std::memcmp(value,"RGBA",4));
    }
    CHECK(log.frees == 1 && !IOSurfaceGetUseCount(s) && !dev.session->close());
    std::puts("PASS drawable usage 23 and sRGB view share one import and mapping");
}

void lifetime(IOSurfaceRef s)
{
    Log log;
    Transport *ch = nullptr;
    auto dev = open(log, s, "ok", &ch);
    IOSurfaceIncrementUseCount(s);
    @autoreleasepool {
        auto plain = [dev newTextureWithDescriptor:targetDescriptor(w, h)];
        CHECK(plain && !plain.iosurface && !plain.iosurfacePlane);
        auto descriptor = targetDescriptor(w, h);
        descriptor.usage |= MTLTextureUsageShaderRead;
        descriptor.hazardTrackingMode = MTLHazardTrackingModeTracked;
        auto t = [dev newTextureWithDescriptor:descriptor iosurface:s plane:0];
        descriptor.width = 1;
        CHECK(t.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) && !t.isFramebufferOnly);
        CHECK(t && t.width == w && t.iosurface == s && !t.iosurfacePlane && t.allocatedSize == extent &&
              t.bytesPerRow == stride && t.device == dev && t.storageMode == MTLStorageModeShared &&
              t.hazardTrackingMode == MTLHazardTrackingModeTracked && !t.backing->contents() &&
              t.backing->gpuAddress() == ch->gpu);
        CHECK(!bindImage(dev,s) && IOSurfaceGetUseCount(s) == 2 && dev.currentAllocatedSize == 2 * extent);
        CHECK(dev.session->close() == kIOReturnBusy);
        ch->collide = true;
        Session::AllocDetail detail{};
        std::unique_ptr<Buffer> collision;
        CHECK(dev.session->newBuffer(4096,collision,&detail) == kIOReturnBadMessageID && !collision);
        CHECK(detail.error == kIOReturnBadMessageID && !detail.cleanup && detail.stage &&
              !std::strcmp(detail.stage,"surface-overlap") && dev.currentAllocatedSize == 2 * extent);
        ch->collide = false;
        CHECK(t.iosurface == s && plain.device == dev && !log.frees);
    }
    CHECK(IOSurfaceGetUseCount(s) == 1 && log.frees == 1 && !dev.currentAllocatedSize);
    IOSurfaceDecrementUseCount(s);
    @autoreleasepool {
        ch->collide = true;
        auto ordinary = [dev newBufferWithLength:4096 options:0];
        CHECK(ordinary && !bindImage(dev,s) && ordinary.length == 4096 && log.imports == 1);
        ch->collide = false;
    }
    @autoreleasepool {
        auto t = bindImage(dev, s);
        CHECK(t && t.iosurface == s && IOSurfaceGetUseCount(s) == 1);
    }
    CHECK(!dev.session->close() && log.frees == 2 && !IOSurfaceGetUseCount(s));
}

void concurrent(IOSurfaceRef s)
{
    constexpr unsigned n = 8;
    std::array<Log,n> logs{};
    __strong xMetalDevice *dev[n]{};
    __strong xMetalTexture *textures[n]{};
    std::array<std::thread,n> workers;
    for (unsigned i = 0; i < n; ++i) dev[i] = open(logs[i], s);
    for (unsigned i = 0; i < n; ++i)
        workers[i] = std::thread([&,i] { @autoreleasepool { textures[i] = bindImage(dev[i], s); } });
    for (auto &worker : workers) worker.join();
    CHECK(IOSurfaceGetUseCount(s) == 1);
    unsigned winners = 0;
    for (unsigned i = 0; i < n; ++i) {
        winners += !!textures[i];
        textures[i] = nil;
        CHECK(!dev[i].session->close() && logs[i].imports == logs[i].frees);
    }
    CHECK(winners == 1 && !IOSurfaceGetUseCount(s));
}

xMetalCommandBuffer *triangle(xMetalDevice *dev, IOSurfaceRef s, NSString *dir, bool wc,
                               xMetalTexture *owned = nil, NSError *__strong *failure = nullptr)
{
    xMetalCommandBuffer *cmd = nil;
    @autoreleasepool {
        auto image = owned ?: bindImage(dev, s, wc);
        CHECK(image.cpuCacheMode == (wc ? MTLCPUCacheModeWriteCombined : MTLCPUCacheModeDefaultCache));
        CHECK(bool(image.resourceOptions & MTLResourceCPUCacheModeWriteCombined) == wc);
        if (!owned) CHECK(image && image.iosurface == s && image.bytesPerRow == IOSurfaceGetBytesPerRow(s));
        auto data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"matrix.metallib"]];
        CHECK(data.length);
        auto blob = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        auto library = [dev newLibraryWithData:blob error:&error];
        CHECK(library && !error);
        auto pipeline = [xMetalRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"passVertex"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"shadeTint"];
        auto layout = [MTLVertexDescriptor vertexDescriptor];
        for (unsigned i = 0; i < 2; ++i) {
            layout.attributes[i].format = MTLVertexFormatFloat4;
            layout.attributes[i].offset = i * 16;
            layout.attributes[i].bufferIndex = 0;
        }
        layout.layouts[0].stride = 32;
        pipeline.vertexDescriptor = layout;
        pipeline.colorPixelFormat = image.pixelFormat;
        auto state = [dev newRenderPipelineStateWithDescriptor:pipeline error:&error];
        if (!state && failure) { *failure = error; return nil; }
        CHECK(state && !error);
        auto q = [dev newCommandQueue];
        auto vertices = [dev newBufferWithLength:96 options:0];
        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = image;
        pass.loadAction = MTLLoadActionLoad;
        pass.storeAction = MTLStoreActionStore;
        cmd = [q commandBuffer];
        auto render = [cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(vertices && render);
        [render setRenderPipelineState:state];
        [render setVertexBuffer:vertices offset:0 atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
    }
    return cmd;
}

#if defined(XMETAL_FDL)
// A direct offscreen IOSurface does not have an Apple GPU fence. Observe
// publication through its modification seed, never through application pixels.
void directPublication(NSString *dir)
{
    enum Case { Serial, Concurrent, ExternalWrite, Drawable, Framebuffer };
    for (auto test : {Serial, Concurrent, ExternalWrite, Drawable, Framebuffer}) {
        const bool display = test == Drawable || test == Framebuffer;
        const bool conflict = test == ExternalWrite;
        auto s = makeImage(31,32,256,8192,0,0x52476841,false,false,8);
        CHECK(s);
        Log log;
        auto dev = open(log,s,test == Serial ? "sample" : "publication");
        CHECK(dev.session->concurrentWait() == (test != Serial));
        @autoreleasepool {
            auto d = targetDescriptor(31,32);
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.usage |= MTLTextureUsageShaderRead;
            if (test == Drawable) [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
            if (test == Framebuffer) [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
            auto target = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(target && !target.backing->contents() && log.imports == 1 && log.maps == 1);
            auto cmd = triangle(dev,s,dir,false,target);
            const auto start = IOSurfaceGetSeed(s);
            __block uint32_t scheduled = 0, completed = 0;
            [cmd addScheduledHandler:^(xMetalCommandBuffer *) { scheduled = IOSurfaceGetSeed(s); }];
            [cmd addCompletedHandler:^(xMetalCommandBuffer *) { completed = IOSurfaceGetSeed(s); }];
            [cmd commit];
            log.wait(log.entered);
            CHECK(IOSurfaceGetSeed(s) == start);
            CHECK(cmd.status == (display ? MTLCommandBufferStatusScheduled : MTLCommandBufferStatusCommitted));
            if (conflict) {
                CHECK(!IOSurfaceLock(s,0,nullptr));
                CHECK(!IOSurfaceUnlock(s,0,nullptr));
            }
            dispatch_semaphore_signal(log.leave);
            [cmd waitUntilCompleted];
            const auto expected = start + unsigned(!display);
            CHECK(scheduled == expected && completed == expected && IOSurfaceGetSeed(s) == expected);
            CHECK(conflict ? cmd.status == MTLCommandBufferStatusError && cmd.error :
                             cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            if (!display && !conflict) {
                d.usage = MTLTextureUsageShaderRead;
                auto sample = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(sample && sample.backing == target.backing && log.imports == 1);
                std::unique_ptr<Buffer> linear;
                CHECK(!dev.session->newBuffer(256,linear));
                Copy read{sample.backing,0,linear.get(),0,256};
                Copy write{linear.get(),0,target.backing,0,256};
                Completion done{};
                dispatch_semaphore_signal(log.leave);
                CHECK(!dev.session->execute(&read,1,1000000000,done) && done.retired);
                log.wait(log.entered);
                CHECK(IOSurfaceGetSeed(s) == expected);
                dispatch_semaphore_signal(log.leave);
                CHECK(!dev.session->execute(&write,1,1000000000,done) && done.retired);
                log.wait(log.entered);
                CHECK(IOSurfaceGetSeed(s) == expected + 1);

                Session::Batch batch(*dev.session);
                CHECK(!batch.blit(&write,1));
                batch.encoderBoundary();
                CHECK(!batch.blit(&read,1));
                std::thread submit([&] { CHECK(!batch.execute(1000000000,done) && done.retired); });
                for (unsigned receipt = 0; receipt < 2; ++receipt) {
                    log.wait(log.entered);
                    CHECK(IOSurfaceGetSeed(s) == expected + 1);
                    dispatch_semaphore_signal(log.leave);
                }
                submit.join();
                CHECK(IOSurfaceGetSeed(s) == expected + 2);
            }
        }
        CHECK(!dev.session->close() && log.frees == 1 && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    std::puts("PASS direct RGhA publication, serial/async, alias read then write, peer seed and display exclusions");
}
#endif

void submissionCollision(NSString *dir, IOSurfaceRef s)
{
    Log log;
    Transport *ch = nullptr;
    auto dev = open(log,s,"async",&ch);
    @autoreleasepool {
        auto image = bindImage(dev,s);
        CHECK(image && IOSurfaceGetUseCount(s)==1);
        const auto seed = IOSurfaceGetSeed(s);
        @autoreleasepool {
            auto cmd = triangle(dev,s,dir,false,image);
            ch->collide = true;
            [cmd commit];
            [cmd waitUntilCompleted];
            NSError *cause = cmd.error.userInfo[NSUnderlyingErrorKey];
            CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence &&
                  cmd.failureStage && !std::strcmp(cmd.failureStage,"submit") && cause.code == kIOReturnBadMessageID);
        }
        const auto allocated = log.events.allocations;
        NSError *error = nil;
        CHECK(!triangle(dev,s,dir,false,image,&error));
        CHECK([error.localizedDescription containsString:@"Could not upload render program (0xe00002c6)"]);
        CHECK(log.events.allocations==allocated+1);
        CHECK(!log.events.submissions && !log.events.waits && IOSurfaceGetSeed(s)==seed);
        CHECK(dev.currentAllocatedSize==extent && log.events.allocations==log.events.frees);
        ch->collide = false;
        auto retry = triangle(dev,s,dir,false,image);
        [retry commit];
        [retry waitUntilCompleted];
        CHECK(retry.status==MTLCommandBufferStatusCompleted && retry.submittedFence==1 && !retry.error);
    }
    CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s) && log.events.submissions==1 && log.events.waits==1);
    CHECK(log.events.allocations==log.events.frees && log.events.maps==log.events.unmaps);
    std::puts("PASS injected map overlap: submit and PSO reject e00002c6, no fence, no leaked BO, retry fence 1");
}

// QuartzCore requests landscape over the physical portrait framebuffer.
// Inspect the real staging allocation at WaitFence and supply synthetic
// results there. No IOSurface bytes may change until retirement.
void turnedFramebuffer(NSString *dir)
{
    constexpr size_t W=2772,H=1272,row=5120,bytes=row*W,gpuPitch=(W*4+63)&~size_t(63);
    for (unsigned r : {1u,3u,4u}) {
        auto cache = r==3 ? kIOSurfaceMapWriteCombineCache : kIOMapRealTimeCache;
        auto s=makeImage(H,W,row,bytes,0,0x42475241,false,false,4,cache);
        CHECK(s && IOSurfaceGetAllocSize(s)==bytes);
        Transport *ch=nullptr;
        Log log;
        log.inspectStaging=true;
        auto dev=open(log,s,"staged-async",&ch);
        @autoreleasepool {
            auto d=targetDescriptor(W,H);
            if (r!=4) d.usage|=MTLTextureUsageShaderRead;
            [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
            [(id<SurfaceDisplayFramebuffer>)d setRotation:r];
            for (unsigned i=0;i<7;++i) {
                MTLTextureDescriptor *bad=[d copy];
                if (i==0) [(id<SurfaceDisplayFramebuffer>)bad setRotation:2];
                if (i==1) [(id<SurfaceDisplayFramebuffer>)bad setFramebufferOnly:NO];
                if (i==2) bad.width=W-4;
                if (i==3) bad.usage|=MTLTextureUsageShaderWrite;
                if (i==4) bad.hazardTrackingMode=MTLHazardTrackingModeUntracked;
                if (i==5) [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES];
                if (i==6) bad.pixelFormat=MTLPixelFormatRGBA8Unorm;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            }
            auto target=[dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(target && target.width==W && target.height==H && target.bytesPerRow==gpuPitch);
            CHECK(target.isFramebufferOnly && !target.ubwcDrawable && !target.ubwcCompanion &&
                  [(id<SurfaceDisplayFramebuffer>)target rotation]==r && target.iosurface==s);
            CHECK(IOSurfaceGetUseCount(s)==1 && !log.imports && !log.maps);
            uint32_t word=0;
            mustReject([&]{ [target getBytes:&word bytesPerRow:4 fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0]; });
            auto portrait=targetDescriptor(H,W);
            portrait.usage|=MTLTextureUsageShaderRead;
            CHECK(![dev newTextureWithDescriptor:portrait iosurface:s plane:0]);
            ch->gpu=target.backing->gpuAddress();
            ch->stagedExtent=target.allocatedSize;
            std::vector<uint32_t> expected(bytes/4,0xabadcafe);
            for (size_t y=0;y<W;++y)
                for (size_t x=0;x<H;++x) expected[y*(row/4)+x]=uint32_t((y<<16)|x);
            CHECK(!IOSurfaceLock(s,0,nullptr));
            std::memcpy(IOSurfaceGetBaseAddress(s),expected.data(),bytes);
            CHECK(!IOSurfaceUnlock(s,0,nullptr));
            auto verify=[&] {
                CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
                CHECK(!std::memcmp(IOSurfaceGetBaseAddress(s),expected.data(),bytes));
                CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
            };
            for (unsigned frame=0;frame<4;++frame) @autoreleasepool {
                xMetalCommandBuffer *cmd=nil;
                if (frame==2) {
                    cmd=[[dev newCommandQueue] commandBuffer];
                    auto pass=[xMetalRenderPassDescriptor new];
                    pass.colorTexture=target;
                    pass.loadAction=MTLLoadActionClear;
                    pass.storeAction=MTLStoreActionStore;
                    auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(enc);
                    [enc endEncoding];
                } else cmd=triangle(dev,s,dir,false,target);
                const auto seed=IOSurfaceGetSeed(s);
                [cmd commit];
                log.wait(log.entered);
                CHECK(IOSurfaceGetSeed(s)==seed);
                verify();
                auto bo=reinterpret_cast<uint32_t *>(ch->host.translate(ch->gpu,gpuPitch*H,3));
                auto previous=expected;
                for (size_t y=0;y<H;++y) {
                    for (size_t x=0;x<W;++x) {
                        const size_t storedY=r==3 ? W-1-x : x;
                        auto &v=bo[y*(gpuPitch/4)+x];
                        if (frame==2) v=0x4080abcd;
                        else {
                            CHECK(v==previous[storedY*(row/4)+(r==1 ? H-1-y : y)]);
                            if (!frame || !(x%97)) v ^= frame ? 0x24680000 : 0x81230000;
                        }
                        expected[storedY*(row/4)+(r==3 ? y : H-1-y)]=v;
                    }
                }
                if (frame==3) {
                    CHECK(!IOSurfaceLock(s,0,nullptr));
                    CHECK(!IOSurfaceUnlock(s,0,nullptr));
                }
                dispatch_semaphore_signal(log.leave);
                [cmd waitUntilCompleted];
                if (frame==3) {
                    CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error);
                    expected.swap(previous);
                    verify();
                    continue;
                }
                CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(IOSurfaceGetSeed(s)==seed+1);
                verify();
            }
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s) && !log.imports && !log.maps &&
              log.events.submissions==4 && log.events.waits==4 && log.events.allocations==log.events.frees);
        CFRelease(s);
        std::printf("PASS rotated BGRA framebuffer rotation=%u logical=2772x1272 stored=1272x2772 LOAD/CLEAR/STORE partial padding seed and external change\n",r);
    }
}

// Offscreen icon textures can occupy a subregion of a larger pooled IOSurface.
void sharedSrgbCompute(NSString *dir)
{
    auto surface=makeImage(128,128,512,65536);
    CHECK(surface);
    struct Region { NSUInteger width, height; };
    for (auto view : {Region{128,128},Region{84,84},Region{37,63},Region{84,42},Region{34,49}}) {
        const bool staged = (view.height & 3) != 0;
        Log log;
        Transport *ch=nullptr;
        log.inspectStaging=staged;
        auto dev=open(log,surface,staged ? "staged-async" : "async",&ch);
        @autoreleasepool {
            auto d=targetDescriptor(view.width,view.height);
            d.pixelFormat=MTLPixelFormatBGRA8Unorm_sRGB;
            d.usage=MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            for (unsigned i=0;i<5;++i) {
                MTLTextureDescriptor *bad=[d copy];
                if (!i) bad.hazardTrackingMode=MTLHazardTrackingModeUntracked;
                if (i==1) [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES];
                if (i==2) bad.width=129;
                if (i==3) bad.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
                if (i==4) bad.height=129;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:surface plane:0]);
            }
            CHECK(!log.imports);
            auto dst=[dev newTextureWithDescriptor:d iosurface:surface plane:0];
            CHECK(dst && dst.iosurface==surface && dst.pixelFormat==d.pixelFormat &&
                  dst.usage==d.usage && dst.bytesPerRow==512 && dst.storageMode==MTLStorageModeShared);
            if (staged) {
                ch->stagedExtent=dst.allocatedSize;
                ch->gpu=dst.backing->gpuAddress();
                CHECK(!IOSurfaceLock(surface,0,nullptr));
                std::memset(IOSurfaceGetBaseAddress(surface),0x35,65536);
                CHECK(!IOSurfaceUnlock(surface,0,nullptr));
            }
            d.usage=MTLTextureUsageShaderRead;
            auto alias=[dev newTextureWithDescriptor:d iosurface:surface plane:0];
            CHECK(alias && alias.backing==dst.backing);
            auto src=[dev newTextureWithDescriptor:d];
            NSError *error=nil;
            auto lib=[dev newLibraryWithFile:[dir stringByAppendingPathComponent:@"matrix.metallib"] error:&error];
            auto state=[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"copyPixels"] error:&error];
            CHECK(src && state && !error);
            auto cmd=[[dev newCommandQueue] commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:state];
            [enc setTexture:src atIndex:0];
            [enc setTexture:dst atIndex:1];
            auto threads=MTLSizeMake(64,4,1);
            if (view.width==128) [enc dispatchThreadgroups:MTLSizeMake(2,32,1) threadsPerThreadgroup:threads];
            else [enc dispatchThreads:MTLSizeMake(view.width,view.height,1) threadsPerThreadgroup:threads];
            [enc endEncoding];
            [cmd commit];
            if (staged) {
                log.wait(log.entered);
                auto bo=ch->host.translate(ch->gpu,ch->stagedExtent,3);
                for (size_t y=0;y<view.height;++y)
                    CHECK(std::all_of(bo+512*y,bo+512*y+4*view.width,[](uint8_t v) { return v==0x35; }));
                // Mock a write to the entire allocation, including GPU padding.
                std::memset(bo,0xd2,ch->stagedExtent);
                dispatch_semaphore_signal(log.leave);
            }
            [cmd waitUntilCompleted];
            if (staged) {
                CHECK(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,nullptr));
                auto bytes=static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(surface));
                bool intact=true;
                for (size_t i=0;i<65536;++i)
                    intact &= bytes[i]==(i/512<view.height && i%512<4*view.width ? 0xd2 : 0x35);
                CHECK(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,nullptr));
                CHECK(intact);
            }
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
        }
        CHECK(log.events.submissions==1 && log.events.waits==1 && !dev.session->close());
        CHECK(log.imports==unsigned(!staged) && log.frees==log.imports && !IOSurfaceGetUseCount(surface));
    }
    CFRelease(surface);
    std::puts("PASS shared BGRA8 sRGB IOSurface compute 128x128 and 84x84 on 128x128 at 64x4x1, partial tiles and pool guards");
}

void asyncResidency(NSString *dir, IOSurfaceRef s)
{
    Log log;
    auto dev=open(log,s,"async");
    @autoreleasepool {
        auto desc=targetDescriptor(w,h);
        desc.usage|=MTLTextureUsageShaderRead;
        auto surface=[dev newTextureWithDescriptor:desc iosurface:s plane:0];
        auto alias=[surface newTextureViewWithPixelFormat:surface.pixelFormat];
        auto a=[dev newTextureWithDescriptor:targetDescriptor(w,h)];
        auto b=[dev newTextureWithDescriptor:targetDescriptor(w,h)];
        auto queue=[dev newCommandQueue];
        CHECK(dev.session->concurrentWait() && surface && alias && surface.backing==alias.backing && a && b);
        NSError *error=nil;
        auto lib=[dev newLibraryWithFile:[dir stringByAppendingPathComponent:@"matrix.metallib"] error:&error];
        auto state=[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"copyPixels"] error:&error];
        desc.usage=MTLTextureUsageShaderWrite;
        auto result=[dev newTextureWithDescriptor:desc];
        CHECK(state && !error && result);
        auto verify=[&](xMetalCommandBuffer *cmd, bool valid) {
            const auto prior=log.events.submissions;
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(log.events.submissions==prior+unsigned(valid) && log.events.waits==log.events.submissions);
            CHECK(valid ? cmd.submittedFence && cmd.status==MTLCommandBufferStatusCompleted && !cmd.error :
                          !cmd.submittedFence && cmd.status==MTLCommandBufferStatusError && cmd.error);
        };
        auto copy=[&](xMetalTexture *src,xMetalTexture *dst,bool valid) {
            auto cmd=[queue commandBuffer];
            auto encoder=[cmd blitCommandEncoder];
            [encoder copyFromTexture:src toTexture:dst];
            [encoder endEncoding];
            verify(cmd,valid);
        };
        uint32_t old=0;
        for (bool resident : {false,true}) {
            CHECK(!IOSurfaceSetPurgeable(s,resident ? kIOSurfacePurgeableNonVolatile : kIOSurfacePurgeableVolatile,&old));
            copy(a,b,true);
            copy(surface,b,resident);
            copy(b,alias,resident);
            verify(triangle(dev,s,dir,false,alias),resident);
            auto cmd=[queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:state];
            [enc setTexture:alias atIndex:0];
            [enc setTexture:result atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(7,8,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            verify(cmd,resident);
        }
    }
    CHECK(log.events.submissions==6 && !dev.session->close());
    CHECK(log.imports==1 && log.frees==1 && !IOSurfaceGetUseCount(s));
    std::puts("PASS async idle volatile surface, direct read, alias write/render/compute and recovery");
}

// The host observes the real draw submission but never executes the shader.
// Deliberately omit import capability. A live receipt reaches Unsupported,
// while stale or missing evidence is rejected before the capability check.
void receiptAfterCPU(NSString *dir, IOSurfaceRef fixture, bool timeout)
{
    Log log;
    auto dev = open(log, fixture, timeout ? "cpu-timeout" : "cpu-draw");
    @autoreleasepool {
        auto d = targetDescriptor(OwnedSurface::width, OwnedSurface::height);
        auto t = [dev newTextureWithDescriptor:d];
        CHECK(t && !t.iosurface && t.bytesPerRow == OwnedSurface::pitch);
        auto cmd = triangle(dev, fixture, dir, false, t);
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.submittedFence && log.events.submissions == 1 && !log.imports);
        uint32_t value = 0x31323334;
        auto region = MTLRegionMake2D(0, 0, 1, 1);
        auto read = [&]{ [t getBytes:&value bytesPerRow:4 fromRegion:region mipmapLevel:0]; };
        auto write = [&]{ [t replaceRegion:region mipmapLevel:0 withBytes:&value bytesPerRow:4]; };
        if (timeout) {
            CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error);
            mustReject(read, NSInternalInconsistencyException);
            mustReject(write, NSInternalInconsistencyException);
            CHECK(value == 0x31323334);
        } else {
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            Completion done{};
            std::unique_ptr<OwnedSurface> out;
            auto check = [&]{ return Session::copyRetiredDraw(*t.backing,cmd.submittedFence,out,done); };
            CHECK(check() == kIOReturnUnsupported);
            read();
            CHECK(check() == kIOReturnUnsupported);
            value = 0x41424344;
            write();
            CHECK(check() == kIOReturnBadArgument);
            CHECK(!out && !log.imports && log.events.submissions == 1);
        }
    }
    CHECK(bool(dev.session->close()) == timeout);
    std::printf("PASS CPU transfer after %s\n",timeout ? "wait timeout rejection" : "draw receipt invalidation");
}

void exercise(NSString *dir, IOSurfaceRef s, std::string mode)
{
    Log log, alternate;
    const bool wc = mode.compare(0, 3, "wc-") == 0;
    auto dev = open(log, s, mode);
    auto other = open(alternate, s, wc ? "wc-ok" : "ok");
    if (wc) mode.erase(0, 3);
    bool ok = mode == "ok";
    if (ok || mode == "timeout" || mode == "fault" || mode == "suspend" ||
        mode == "submit" || mode == "zero-fence") {
        auto cmd = triangle(dev, s, dir, wc);
        CHECK(!log.frees && IOSurfaceGetUseCount(s) == 1);
        [cmd commit];
        if (mode != "submit" && mode != "zero-fence") {
            log.wait(log.entered);
            CHECK(IOSurfaceGetUseCount(s) == 1 && !bindImage(other, s, wc) && !log.frees);
            dispatch_semaphore_signal(log.leave);
        }
        [cmd waitUntilCompleted];
        CHECK(ok ? cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence :
                   cmd.status == MTLCommandBufferStatusError && cmd.error);
        CHECK(log.inspections == (mode != "submit" && mode != "zero-fence"));
        CHECK(log.events.allocations == 4); // vertices, VS, FS and IB, no duplicate render BO
    } else {
        @autoreleasepool {
            auto buffer = mode == "duplicate" ? [dev newBufferWithLength:4096 options:0] : nil;
            auto t = bindImage(dev,s,wc);
            CHECK((mode == "free") == bool(t));
            if (mode == "duplicate") CHECK(buffer && buffer.length == 4096);
        }
    }
    CHECK(log.imports == 1 && log.frees == unsigned(ok));
    CHECK(bool(dev.session->close()) != ok);
    CHECK(IOSurfaceGetUseCount(s) == int(!ok));
    if (ok) {
        @autoreleasepool { auto t = bindImage(other,s,wc); CHECK(t && t.iosurface == s); }
        CHECK(alternate.frees == 1 && !IOSurfaceGetUseCount(s));
    } else {
        CHECK(!bindImage(other,s,wc) && !alternate.imports);
        IOSurfaceRef independent = makeImage(w,h,stride,extent);
        CHECK(independent && !bindImage(other, independent, wc) && !alternate.imports);
        CFRelease(independent);
    }
    CHECK(!other.session->close());
}

void compositor(NSString *dir, IOSurfaceRef wc)
{
    auto d = targetDescriptor(IOSurfaceGetWidth(wc), IOSurfaceGetHeight(wc));
    const auto format=IOSurfaceGetPixelFormat(wc);
    if (format==0x6c313072) d.pixelFormat=MTLPixelFormatBGR10A2Unorm;
    if (format==0x52476841) d.pixelFormat=MTLPixelFormatRGBA16Float;
    d.usage |= MTLTextureUsageShaderRead;
    const auto pixel = IOSurfaceGetBytesPerElement(wc);
    auto cached = makeImage(d.width,d.height,IOSurfaceGetBytesPerRow(wc),IOSurfaceGetAllocSize(wc),0,format,false,false,pixel);
    CHECK(cached);
    for (const std::string mode : {"ok","no-probe","server","wc-no-probe","wc-not-server","wc-old","wc-readonly","wc-not-wc"}) {
        Log log;
        auto s = mode == "server" ? cached : wc;
        auto dev = open(log,s,mode);
        const bool stagedServerBGRA = mode == "server" && format == 0x42475241;
        const bool uncachedAppWC = mode == "ok";
        @autoreleasepool {
            auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(bool(image) == (stagedServerBGRA || uncachedAppWC));
            if (stagedServerBGRA)
                CHECK(image.iosurface == s && image.bytesPerRow == IOSurfaceGetBytesPerRow(s) &&
                      image.cpuCacheMode == MTLCPUCacheModeDefaultCache && IOSurfaceGetUseCount(s) == 1);
            if (uncachedAppWC)
                CHECK(image.iosurface == s && image.bytesPerRow == IOSurfaceGetBytesPerRow(s) &&
                      image.cpuCacheMode == MTLCPUCacheModeWriteCombined && IOSurfaceGetUseCount(s) == 1);
        }
        const unsigned attempts = mode != "no-probe" && mode != "server" && mode != "wc-no-probe";
        CHECK(log.imports == attempts && log.maps == attempts && log.frees == attempts);
        CHECK(!IOSurfaceGetUseCount(s) && !dev.currentAllocatedSize && !dev.session->close());
    }
    CFRelease(cached);
    Log log;
    auto dev = open(log,wc,"wc-ok");
    @autoreleasepool {
        MTLTextureDescriptor *other = [d copy];
        for (auto usage : {MTLTextureUsageRenderTarget,MTLTextureUsageUnknown}) {
            other.usage = usage;
            CHECK(![dev newTextureWithDescriptor:other iosurface:wc plane:0] && !log.imports);
        }
        auto image = [dev newTextureWithDescriptor:d iosurface:wc plane:0];
        CHECK(image && image.iosurface == wc && image.usage == d.usage &&
              image.cpuCacheMode == MTLCPUCacheModeWriteCombined && d.cpuCacheMode == MTLCPUCacheModeDefaultCache);
        CHECK(image.bytesPerRow == IOSurfaceGetBytesPerRow(wc) && image.pixelFormat == d.pixelFormat);
        uint64_t value = 0;
        auto r = MTLRegionMake2D(0,0,1,1);
        mustReject([&]{ [image getBytes:&value bytesPerRow:pixel fromRegion:r mipmapLevel:0]; });
        mustReject([&]{ [image replaceRegion:r mipmapLevel:0 withBytes:&value bytesPerRow:pixel]; });
        auto cmd = triangle(dev,wc,dir,true,image);
        [cmd commit];
        log.wait(log.entered);
        CHECK(!log.frees && IOSurfaceGetUseCount(wc) == 1);
        dispatch_semaphore_signal(log.leave);
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    }
    CHECK(log.imports == 1 && log.maps == 1 && log.frees == 1 && log.inspections == 1);
    @autoreleasepool {
        MTLTextureDescriptor *other = [d copy];
        other.usage = MTLTextureUsageShaderRead;
        auto sampled = [dev newTextureWithDescriptor:other iosurface:wc plane:0];
        CHECK(sampled && sampled.iosurface == wc && sampled.usage == MTLTextureUsageShaderRead &&
              sampled.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              sampled.bytesPerRow == IOSurfaceGetBytesPerRow(wc) && sampled.pixelFormat == d.pixelFormat);
        // GPU read capability must not make an imported WC texture a
        // host-readable uniform or indirect argument, even before first use.
        Session::Batch noSnapshot(*dev.session);
        uint64_t sentinel = UINT64_C(0xbad1bad2bad3bad4);
        CHECK(!noSnapshot.readIndirect(sampled.backing, 0, sentinel));
        CHECK(!noSnapshot.readBuildInput(sampled.backing, 0, &sentinel, sizeof(sentinel)));
        CHECK(sentinel == UINT64_C(0xbad1bad2bad3bad4));
        uint64_t sampleVal = 0;
        auto sr = MTLRegionMake2D(0,0,1,1);
        mustReject([&]{ [sampled getBytes:&sampleVal bytesPerRow:pixel fromRegion:sr mipmapLevel:0]; });
        mustReject([&]{ [sampled replaceRegion:sr mipmapLevel:0 withBytes:&sampleVal bytesPerRow:pixel]; });
    }
    CHECK(log.imports == 2 && log.maps == 2 && log.frees == 2 && !IOSurfaceGetUseCount(wc));
    // Actually submit, retire, release and reuse a pure WC ShaderRead surface in a sampled draw.
    {
        NSString *fragPath = [dir stringByAppendingPathComponent:@"fragment.metallib"];
        CHECK([[NSFileManager defaultManager] fileExistsAtPath:fragPath]);
        Log sampleLog;
        auto sampleDev = open(sampleLog, wc, "wc-sample");
        @autoreleasepool {
            auto q = [sampleDev newCommandQueue];
            NSError *error = nil;
            auto lib = [sampleDev newLibraryWithFile:fragPath error:&error];
            CHECK(lib && !error);
            auto rp = [MTLRenderPipelineDescriptor new];
            rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto v = [lib newFunctionWithName:@"canvas"];
            auto f = [lib newFunctionWithName:@"texelAtPixel"];
            auto pso = [sampleDev newRenderPipelineStateWithDescriptor:rp vertexFunction:v fragmentFunction:f error:&error];
            CHECK(pso && !error);
            auto outDesc = targetDescriptor(64, 64);
            auto target = [sampleDev newTextureWithDescriptor:outDesc];
            CHECK(target);
            MTLTextureDescriptor *readDesc = [d copy];
            readDesc.usage = MTLTextureUsageShaderRead;
            for (unsigned iter = 1; iter <= 2; ++iter) @autoreleasepool {
                auto sampled = [sampleDev newTextureWithDescriptor:readDesc iosurface:wc plane:0];
                CHECK(sampled && sampled.iosurface == wc && sampled.usage == MTLTextureUsageShaderRead &&
                      sampled.cpuCacheMode == MTLCPUCacheModeWriteCombined && IOSurfaceGetUseCount(wc) == 1);
                auto cmd = [q commandBuffer];
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = target;
                pass.loadAction = MTLLoadActionClear;
                pass.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                uint32_t mip = 0;
                [enc setRenderPipelineState:pso];
                [enc setFragmentTexture:sampled atIndex:0];
                [enc setFragmentBytes:&mip length:sizeof(mip) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                sampleLog.wait(sampleLog.entered);
                CHECK(sampleLog.frees == iter - 1 && IOSurfaceGetUseCount(wc) == 1);
                dispatch_semaphore_signal(sampleLog.leave);
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == iter);
            }
        }
        CHECK(sampleLog.imports == 2 && sampleLog.maps == 2 && sampleLog.frees == 2 && sampleLog.inspections == 2);
        CHECK(!IOSurfaceGetUseCount(wc) && !sampleDev.session->close());
    }
    @autoreleasepool {
        d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        auto image = [dev newTextureWithDescriptor:d iosurface:wc plane:0];
        CHECK(image && image.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              image.resourceOptions == (MTLResourceHazardTrackingModeUntracked | MTLResourceCPUCacheModeWriteCombined));
    }
    CHECK(log.imports == 3 && log.maps == 3 && log.frees == 3);
    @autoreleasepool {
        MTLTextureDescriptor *sw = [d copy];
        sw.usage = MTLTextureUsageShaderWrite;
        sw.hazardTrackingMode = MTLHazardTrackingModeTracked;
        auto writable = [dev newTextureWithDescriptor:sw iosurface:wc plane:0];
        CHECK(writable && writable.iosurface == wc && writable.usage == MTLTextureUsageShaderWrite &&
              writable.cpuCacheMode == MTLCPUCacheModeWriteCombined);
    }
    CHECK(log.imports == 4 && log.maps == 4 && log.frees == 4);
    CHECK(!IOSurfaceGetUseCount(wc) && !dev.session->close());
    std::printf("PASS compositor %08x usage, WC ShaderRead sampled draw + reuse, strict WC role and fence\n",format);
}

void stagedSource(size_t width, size_t row, size_t gpuPitch, size_t height=springHeight,
                  MTLPixelFormat format=MTLPixelFormatRGBA16Float,
                  uint32_t cache=kIOSurfaceMapDefaultCache, size_t alloc=0)
{
    const bool bgra=format==MTLPixelFormatBGRA8Unorm, rgba=format==MTLPixelFormatRGBA8Unorm,
               tenBit=format==MTLPixelFormatBGR10A2Unorm, mask=format==MTLPixelFormatRG8Unorm;
    CHECK(bgra || rgba || tenBit || mask || format==MTLPixelFormatRGBA16Float);
    const size_t span=row*height, bytes=alloc ? alloc : span;
    const size_t pixel=mask ? 2 : bgra || rgba || tenBit ? 4 : 8, visible=width*pixel;
    const size_t copyBytes=std::min<size_t>(256,visible), copyWidth=copyBytes/pixel;
    const uint32_t fourCC=mask ? 0x4c413038 : tenBit ? 0x6c313072 : bgra ? 0x42475241 : rgba ? 0x52474241 : 0x52476841;
    auto s=makeImage(width,height,row,bytes,0,fourCC,false,false,pixel,cache);
    CHECK(s && IOSurfaceGetAllocSize(s)==bytes && IOSurfaceGetCacheMode(s)==cache);
    Log log;
    Transport *ch=nullptr;
    auto dev=open(log,s,"staged-source",&ch);
    @autoreleasepool {
        auto buffer=[dev newBufferWithLength:4096 options:MTLResourceStorageModePrivate];
        auto d=targetDescriptor(width,height);
        d.pixelFormat=format;
        d.usage=MTLTextureUsageShaderRead;
        auto image=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(image && image.iosurface==s && image.bytesPerRow==gpuPitch && IOSurfaceGetUseCount(s)==1);
        CHECK(![dev newBufferWithIOSurface:s]);
        ch->gpu=image.backing->gpuAddress();
        d.width=copyWidth;
        d.height=1;
        auto dst=[dev newTextureWithDescriptor:d];
        auto queue=[dev newCommandQueue];
        CHECK(dst && queue);
        ch->linear=dst.backing->gpuAddress();
        for (unsigned frame=1;frame<=2;++frame) @autoreleasepool {
            CHECK(!IOSurfaceLock(s,0,nullptr));
            auto pixels=static_cast<uint8_t *>(IOSurfaceGetBaseAddress(s));
            std::memset(pixels,0xee,span);
            for (size_t y=0;y<height;++y) {
                auto *line=pixels+y*row;
                std::memset(line,frame+y,visible);
                if (mask) for (size_t x=0;x<width;++x) line[2*x+1]=uint8_t(255-frame-x);
            }
            CHECK(!IOSurfaceUnlock(s,0,nullptr));
            const auto seed=IOSurfaceGetSeed(s);
            auto cmd=[queue commandBuffer];
            auto b=[cmd blitCommandEncoder];
            [b copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,height-1,0)
                    sourceSize:MTLSizeMake(copyWidth,1,1) toTexture:dst destinationSlice:0 destinationLevel:0
             destinationOrigin:MTLOriginMake(0,0,0)];
            [b endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence==frame);
            std::vector<uint8_t> out(copyBytes+2);
            [dst getBytes:out.data()+1 bytesPerRow:copyBytes fromRegion:MTLRegionMake2D(0,0,copyWidth,1) mipmapLevel:0];
            CHECK(!out.front() && !out.back());
            CHECK(IOSurfaceGetSeed(s)==seed && !IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
            CHECK(!std::memcmp(out.data()+1,pixels+(height-1)*row,copyBytes));
            auto bo=ch->host.translate(ch->gpu,gpuPitch*height,3);
            for(size_t y=0;y<height;++y) {
                CHECK(!std::memcmp(bo+y*gpuPitch,pixels+y*row,visible));
                CHECK(std::all_of(pixels+y*row+visible,pixels+(y+1)*row,[](uint8_t x){return x==0xee;}));
            }
            CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
        }
        CHECK(buffer.length==4096 && buffer.storageMode==MTLStorageModePrivate);
    }
    CHECK(!dev.session->close() && !log.imports && !log.maps && !IOSurfaceGetUseCount(s));
    CHECK(log.inspections==2 && log.events.frees==log.events.allocations);
    CFRelease(s);
    std::printf("PASS compositor %s %zux%zu cache=%x two source updates, no import, seed and padding intact\n",
                mask ? "LA08" : tenBit ? "l10r" : bgra ? "BGRA" : rgba ? "RGBA" : "RGhA",width,height,cache);
}

void stagedSurfaceReopen(bool mask, bool writableOwner)
{
    const size_t width = mask ? 156 : 49, height = mask ? 134 : 33;
    const size_t row = mask ? 320 : 208, gpuRow = mask ? 320 : 256;
    const size_t pixelBytes = mask ? 2 : 4, visible = width * pixelBytes;
    const uint32_t fourCC = mask ? 0x4c413038 : 0x42475241;
    auto s = makeImage(width, height, row, row * height, 0, fourCC, false, false, pixelBytes);
    CHECK(s && IOSurfaceGetAllocSize(s) == row * height && IOSurfaceGetBytesPerRow(s) == row);
    Log log, peerLog;
    Transport *channel = nullptr;
    auto dev = open(log, s, "staged-source", &channel);
    auto peer = open(peerLog, s, "staged-source");
    auto d = targetDescriptor(width, height);
    d.pixelFormat = mask ? MTLPixelFormatRG8Unorm : MTLPixelFormatBGRA8Unorm;
    d.usage = MTLTextureUsageShaderRead;
    d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    IOSurfaceIncrementUseCount(s);
    @autoreleasepool {
        constexpr size_t readers = 16;
        __strong xMetalTexture *views[readers]{};
        std::array<std::thread, readers> workers;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        dispatch_semaphore_t start = dispatch_semaphore_create(0);
        xMetalTexture *owner = nil;
        if (writableOwner) {
            MTLTextureDescriptor *write = [d copy];
            write.usage |= MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
            owner = [dev newTextureWithDescriptor:write iosurface:s plane:0];
            CHECK(owner && IOSurfaceGetUseCount(s) == 2);
        }
        for (size_t i = 0; i < readers; ++i) {
            workers[i] = std::thread([&, i] { @autoreleasepool {
                MTLTextureDescriptor *descriptor = [d copy];
                dispatch_semaphore_signal(ready);
                log.wait(start);
                views[i] = [dev newTextureWithDescriptor:descriptor iosurface:s plane:0];
            } });
        }
        for (size_t i = 0; i < readers; ++i) log.wait(ready);
        for (size_t i = 0; i < readers; ++i) dispatch_semaphore_signal(start);
        for (auto &worker : workers) worker.join();
        if (!owner) owner = views[0];
        CHECK(owner && IOSurfaceGetUseCount(s) == 2 && log.events.allocations == 1);
        for (auto view : views) {
            CHECK(view && view.backing == owner.backing && view.bytesPerRow == gpuRow &&
                  view.usage == MTLTextureUsageShaderRead && view.iosurface == s);
        }
        const auto port = IOSurfaceCreateMachPort(s);
        CHECK(port != MACH_PORT_NULL);
        const auto wrapper = IOSurfaceLookupFromMachPort(port);
        mach_port_deallocate(mach_task_self(), port);
        CHECK(wrapper && IOSurfaceGetID(wrapper) == IOSurfaceGetID(s));
        if (IOSurfaceGetBaseAddress(wrapper) == IOSurfaceGetBaseAddress(s)) {
            auto alias = [dev newTextureWithDescriptor:d iosurface:wrapper plane:0];
            CHECK(alias && alias.backing == owner.backing && alias.iosurface == s);
        } else {
            CHECK(![dev newTextureWithDescriptor:d iosurface:wrapper plane:0]);
        }
        CFRelease(wrapper);
        CHECK(![peer newTextureWithDescriptor:d iosurface:s plane:0] && !peerLog.events.allocations);
        MTLTextureDescriptor *invalid = [d copy];
        invalid.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        CHECK(![dev newTextureWithDescriptor:invalid iosurface:s plane:0]);
        invalid.hazardTrackingMode = MTLHazardTrackingModeTracked;
        invalid.height = height - 1;
        CHECK(![dev newTextureWithDescriptor:invalid iosurface:s plane:0]);
        invalid.height = height;
        invalid.usage |= MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        CHECK(![dev newTextureWithDescriptor:invalid iosurface:s plane:0]);
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:1]);
        CHECK(IOSurfaceGetUseCount(s) == 2 && log.events.allocations == 1 && !log.imports && !log.maps);
        IOSurfaceDecrementUseCount(s);
        CHECK(IOSurfaceGetUseCount(s) == 1);

        MTLTextureDescriptor *readbackDescriptor = [d copy];
        const size_t copyBytes = std::min<size_t>(256, visible);
        readbackDescriptor.width = copyBytes / pixelBytes;
        readbackDescriptor.height = 1;
        auto target = [dev newTextureWithDescriptor:readbackDescriptor];
        auto queue = [dev newCommandQueue];
        CHECK(target && queue);
        channel->gpu = owner.backing->gpuAddress();
        channel->linear = target.backing->gpuAddress();
        owner = nil;
        for (unsigned frame = 1; frame <= 2; ++frame) @autoreleasepool {
            CHECK(!IOSurfaceLock(s, 0, nullptr));
            auto *pixels = static_cast<uint8_t *>(IOSurfaceGetBaseAddress(s));
            for (size_t y = 0; y < height; ++y) {
                auto *line = pixels + y * row;
                for (size_t x = 0; x < visible; ++x) line[x] = uint8_t(frame + y + x);
                std::memset(line + visible, 0xee, row - visible);
            }
            CHECK(!IOSurfaceUnlock(s, 0, nullptr));
            const auto seed = IOSurfaceGetSeed(s);
            auto cmd = [queue commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:views[frame] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,height-1,0)
                      sourceSize:MTLSizeMake(copyBytes / pixelBytes,1,1) toTexture:target destinationSlice:0
                 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence == frame && !cmd.error);
            std::vector<uint8_t> out(copyBytes);
            [target getBytes:out.data() bytesPerRow:copyBytes fromRegion:MTLRegionMake2D(0,0,copyBytes / pixelBytes,1)
                 mipmapLevel:0];
            CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, nullptr));
            CHECK(!std::memcmp(out.data(), pixels + (height - 1) * row, copyBytes));
            for (size_t y = 0; y < height; ++y) {
                const auto *tail = pixels + y * row + visible;
                CHECK(std::all_of(tail, tail + row - visible, [](uint8_t value) { return value == 0xee; }));
            }
            CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, nullptr) && IOSurfaceGetSeed(s) == seed);
        }
    }
    CHECK(!IOSurfaceGetUseCount(s) && !log.imports && !log.maps && log.inspections == 2);
    CHECK(log.events.allocations == log.events.frees && !dev.session->close() && !peer.session->close());
    CFRelease(s);
    std::printf("PASS staged %s %zux%zu row=%zu %s owner, concurrent aliases, rights, seed updates and lifetime\n",
                mask ? "LA08" : "BGRA", width, height, row, writableOwner ? "writable" : "read-only");
}

// LA08 is a pair of 8-bit channels. Import through the staged render
// path and verify the GPU allocation separately from the host row tails.
void stagedMask(NSString *dir)
{
    constexpr size_t width=80, height=81, row=192, span=row*height, visible=2*width;
    constexpr uint32_t format=0x4c413038;
    constexpr auto usage=MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    auto s=makeImage(width,height,row,span,0,format,false,false,2);
    CHECK(s && IOSurfaceGetAllocSize(s)==15552 && IOSurfaceGetBytesPerRow(s)==row);
    auto d=targetDescriptor(width,height);
    d.pixelFormat=MTLPixelFormatRG8Unorm;
    d.usage=usage;
    Log log;
    Transport *ch=nullptr;
    auto dev=open(log,s,"staged-server",&ch);
    @autoreleasepool {
        CHECK(![dev newBufferWithIOSurface:s]);
        MTLTextureDescriptor *wrong=[d copy];
        wrong.pixelFormat=MTLPixelFormatR8Unorm;
        CHECK(![dev newTextureWithDescriptor:wrong iosurface:s plane:0]);
        wrong=[d copy];
        wrong.usage=MTLTextureUsageUnknown;
        CHECK(![dev newTextureWithDescriptor:wrong iosurface:s plane:0]);
        wrong=[d copy];
        wrong.pixelFormat=MTLPixelFormatRG8Unorm_sRGB;
        wrong.usage=MTLTextureUsageShaderWrite;
        CHECK(![dev newTextureWithDescriptor:wrong iosurface:s plane:0]);
        wrong=[d copy];
        wrong.cpuCacheMode=MTLCPUCacheModeWriteCombined;
        CHECK(![dev newTextureWithDescriptor:wrong iosurface:s plane:0]);
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:1]);
        @autoreleasepool {
            auto ownedRG8 = [dev newTextureWithDescriptor:d];
            CHECK(ownedRG8 && ownedRG8.pixelFormat == MTLPixelFormatRG8Unorm && ownedRG8.usage == usage);
        }
        for (auto bad:{makeImage(width,height,row,span,0,format,false,false,1),
                       makeImage(width,height,row,span,0,0x4c303038,false,false,2),
                       makeImage(width,height,visible,visible*height,0,format,false,false,2)}) {
            CHECK(bad && ![dev newTextureWithDescriptor:d iosurface:bad plane:0] && !IOSurfaceGetUseCount(bad));
            CFRelease(bad);
        }
        CHECK(!IOSurfaceGetUseCount(s) && !log.imports);
        auto t=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(t && t.iosurface==s && t.usage==usage && t.pixelFormat==MTLPixelFormatRG8Unorm &&
              t.bytesPerRow==row && t.allocatedSize==16384 && IOSurfaceGetUseCount(s)==1);
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        ch->gpu=t.backing->gpuAddress();
        auto cmd=triangle(dev,s,dir,false,t);
        std::vector<uint8_t> expected(span,0x6d);
        for (size_t y=0;y<height;y++) std::memset(expected.data()+y*row,y+1,visible);
        CHECK(!IOSurfaceLock(s,0,nullptr));
        std::memcpy(IOSurfaceGetBaseAddress(s),expected.data(),span);
        CHECK(!IOSurfaceUnlock(s,0,nullptr));
        [cmd commit];
        log.wait(log.entered);
        auto bo=ch->host.translate(ch->gpu,row*84,3);
        for (size_t y=0;y<height;y++)
            CHECK(!std::memcmp(bo+y*row,expected.data()+y*row,visible));
        // The host transport supplies mock output and poisons the GPU row tails.
        std::memset(bo,0xa5,row*84);
        for (size_t y=0;y<height;y++) {
            std::memset(bo+y*row,y+77,visible);
            std::memset(expected.data()+y*row,y+77,visible);
        }
        dispatch_semaphore_signal(log.leave);
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.submittedFence && log.inspections==1 && !log.imports);
        CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
        CHECK(!std::memcmp(IOSurfaceGetBaseAddress(s),expected.data(),span));
        CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
        uint16_t edge=0;
        [t getBytes:&edge bytesPerRow:2 fromRegion:MTLRegionMake2D(width-1,height-1,1,1) mipmapLevel:0];
        CHECK(edge==0x9d9d);
    }
    CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s) && log.events.allocations==log.events.frees);
    CFRelease(s);
    std::puts("PASS LA08 80x81 RG8 store, 192-byte rows, 15552-byte IOSurface, staged padding intact");
}

void iconSample(NSString *dir)
{
    constexpr size_t side=184, row=1472, pitch=1536;
    auto s=makeImage(side,side,row,row*side,0,0x52476841,false,false,8);
    CHECK(s && IOSurfaceGetAllocSize(s)==270848 && IOSurfaceGetBytesPerRow(s)==row);
    Log alternate;
    auto channel=std::make_unique<TimelineChannel>();
    auto *ch=channel.get();
    ch->host.params.flags |= NativeAdrenoParamsImportRwCoherent;
    ch->host.device.va_size=48u<<20;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto dev=[[xMetalDevice alloc] initWithSession:session];
    auto other=open(alternate,s);
    uint64_t gpu=0,linear=0;
    unsigned inspections=0;
    ch->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        CHECK(ib.iova==host.bo(ib.handle).va && IOSurfaceGetUseCount(s)==1);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        if (!inspections++) {
            CHECK(ib.bytes==(sm8850gpu::context::prefixWords+455)*4);
            const auto &prefix=sm8850gpu::context::prefix;
            CHECK(std::equal(prefix.begin(),prefix.end(),p));
            const auto *end=p+ib.bytes/4;
            const uint32_t mrt[]={0x62,pitch/64,pitch*side/64,uint32_t(gpu),uint32_t(gpu>>32),0};
            CHECK(std::search(p,end,std::begin(mrt),std::end(mrt))!=end);
            auto *pixels=host.translate(gpu,pitch*side,3);
            for (size_t y=0;y<side;++y) std::memset(pixels+y*pitch,y+1,row);
        } else {
            CHECK(inspections==2 && ib.bytes==28 && p[1]==64);
            CHECK((p[2]|uint64_t(p[3])<<32)==gpu+pitch*(side-1));
            CHECK((p[4]|uint64_t(p[5])<<32)==linear);
            host.replay(ib);
        }
    };
    @autoreleasepool {
        auto d=targetDescriptor(side,side);
        d.pixelFormat=MTLPixelFormatRGBA16Float;
        d.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto target=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(target && target.bytesPerRow==pitch && IOSurfaceGetUseCount(s)==1);
        gpu=target.backing->gpuAddress();
        auto cmd=triangle(dev,s,dir,false,target);
        [cmd commit];
        ch->await(1,1);
        const auto before=dev.currentAllocatedSize;
        d.usage=MTLTextureUsageShaderRead;
        auto sample=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(sample && sample!=target && sample.usage==MTLTextureUsageShaderRead && sample.iosurface==s);
        CHECK(sample.backing==target.backing && sample.bytesPerRow==pitch && sample.device==dev);
        CHECK(dev.currentAllocatedSize==before && IOSurfaceGetUseCount(s)==1);
        CHECK(![other newTextureWithDescriptor:d iosurface:s plane:0] && !alternate.imports);
        d.width--;
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        d.width++;
        d.usage|=MTLTextureUsageRenderTarget;
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        d.usage=MTLTextureUsageShaderRead;
        auto dst=[dev newTextureWithDescriptor:d];
        auto consumer=[[dev newCommandQueue] commandBuffer];
        auto b=[consumer blitCommandEncoder];
        CHECK(b && dst);
        linear=dst.backing->gpuAddress();
        [b copyFromTexture:sample sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,side-1,0)
                sourceSize:MTLSizeMake(32,1,1) toTexture:dst destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0,0,0)];
        [b endEncoding];
        [consumer commit];
        ch->allow(1);
        ch->await(2,2);
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence==1);
        target=nil;
        ch->allow(1);
        [consumer waitUntilCompleted];
        CHECK(consumer.status==MTLCommandBufferStatusCompleted && consumer.submittedFence==2 && inspections==2);
        CHECK(ch->highWater==1);
        const auto *copied=static_cast<const uint8_t *>(dst.backing->contents());
        CHECK(std::all_of(copied,copied+256,[](uint8_t x){return x==side;}));
        std::vector<uint8_t> bytes(row*side);
        [sample getBytes:bytes.data() bytesPerRow:row fromRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0];
        for(size_t i=0;i<bytes.size();++i) CHECK(bytes[i]==uint8_t(i/row+1));
        CHECK(IOSurfaceGetUseCount(s)==1);
    }
    auto events=ch->snapshot();
    CHECK(!dev.session->close() && !other.session->close());
    CHECK(!IOSurfaceGetUseCount(s) && events.allocations==events.frees);
    CFRelease(s);
    for (bool rwCoherent : {true, false}) {
        struct FlexSampleCase {
            size_t width, height, row, alloc, gpuPitch;
            uint32_t fourcc;
            size_t pixel;
            MTLPixelFormat fmt;
            MTLTextureUsage targetUsage;
        };
        const FlexSampleCase cases[] = {
            {184, 184, 1472, 270848, 1536, 0x52476841, 8, MTLPixelFormatRGBA16Float,
             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {92, 92, 768, 70656, 768, 0x52476841, 8, MTLPixelFormatRGBA16Float,
             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {128, 66, 512, 36864, 512, 0x42475241, 4, MTLPixelFormatBGRA8Unorm,
             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite},
        };
        for (const auto &c : cases) {
            auto img = makeImage(c.width, c.height, c.row, c.alloc, 0, c.fourcc, false, false, c.pixel);
            CHECK(img && IOSurfaceGetAllocSize(img) == c.alloc && IOSurfaceGetBytesPerRow(img) == c.row);
            auto channel2 = std::make_unique<TimelineChannel>();
            auto *t2 = channel2.get();
            t2->host.params.flags |= abi::ParamsSubmitManifestFlex;
            if (rwCoherent) t2->host.params.flags |= NativeAdrenoParamsImportRwCoherent;
            else t2->host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
            t2->host.device.va_size = 48u << 20;
            std::shared_ptr<Session> s2;
            CHECK(!Session::open(std::move(channel2), s2));
            auto d2 = [[xMetalDevice alloc] initWithSession:s2];
            @autoreleasepool {
                auto td = targetDescriptor(c.width, c.height);
                td.pixelFormat = c.fmt;
                td.usage = c.targetUsage;
                td.cpuCacheMode = MTLCPUCacheModeDefaultCache;
                auto rt = [d2 newTextureWithDescriptor:td iosurface:img plane:0];
                CHECK(rt && rt.bytesPerRow == c.gpuPitch && IOSurfaceGetUseCount(img) == 1);
                const auto before2 = d2.currentAllocatedSize;
                td.usage = MTLTextureUsageShaderRead;
                auto sv = [d2 newTextureWithDescriptor:td iosurface:img plane:0];
                CHECK(sv && sv != rt && sv.usage == MTLTextureUsageShaderRead &&
                      sv.iosurface == img && sv.backing == rt.backing &&
                      sv.bytesPerRow == c.gpuPitch && d2.currentAllocatedSize == before2 &&
                      IOSurfaceGetUseCount(img) == 1);
                // Four distinct half-float channels, including non-opaque alpha.
                const std::array<uint8_t, 8> pixel{0x00, 0x34, 0x00, 0x38, 0x00, 0x3a, 0x00, 0x3b};
                std::array<uint8_t, 8> read{};
                const auto edge = MTLRegionMake2D(c.width - 1, c.height - 1, 1, 1);
                [rt replaceRegion:edge mipmapLevel:0 withBytes:pixel.data() bytesPerRow:c.pixel];
                [sv getBytes:read.data() bytesPerRow:c.pixel fromRegion:edge mipmapLevel:0];
                CHECK(std::equal(pixel.begin(), pixel.begin() + c.pixel, read.begin()));
            }
            auto ev2 = t2->snapshot();
            CHECK(!d2.session->close() && !IOSurfaceGetUseCount(img) && ev2.allocations == ev2.frees);
            CFRelease(img);
        }
    }
    std::puts("PASS RGhA 184x184/92x92 + page-aligned 128x66 BGRA8 staged sample alias (Flex ON, RwCoherent ON/OFF)");
}

#if defined(XMETAL_FDL)
void ubwcScanoutCompanion()
{
    auto makeDrawableDesc = [](MTLPixelFormat fmt, size_t width, size_t height, bool drawable,
                               bool fbOnly, MTLTextureUsage usage) {
        auto d = targetDescriptor(width, height);
        d.pixelFormat = fmt;
        d.usage = usage;
        d.cpuCacheMode = MTLCPUCacheModeDefaultCache;
        [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:drawable ? YES : NO];
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:fbOnly ? YES : NO];
        return d;
    };
    const MTLPixelFormat formats[]{MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB};
    for (const char *mode : {"ubwc-ok", "ubwc-notfound", "ubwc-pair-fail", "ubwc-late",
                             "ubwc-wake", "ubwc-unknown", "ubwc-disabled"}) {
        for (MTLPixelFormat fmt : formats) {
            auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241u, false, false, 4, kIOMapRealTimeCache);
            CHECK(s);
            Log log;
            auto dev = open(log, s, mode);
            const bool late = std::strcmp(mode, "ubwc-late") == 0 || std::strcmp(mode, "ubwc-wake") == 0;
            const bool disabled = std::strcmp(mode, "ubwc-disabled") == 0;
            const bool unknown = std::strcmp(mode, "ubwc-unknown") == 0;
            const bool paired = late || std::strcmp(mode, "ubwc-ok") == 0;
            const unsigned imported = paired || std::strcmp(mode, "ubwc-pair-fail") == 0;
            @autoreleasepool {
                auto d = makeDrawableDesc(fmt, 1272, 2772, true, true, MTLTextureUsageRenderTarget);
                auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(t && t.isIOSurfaceBacked && t.isFramebufferOnly && log.imports == 1 && log.maps == 1);
                CHECK(!log.dpuqCalls && !t.ubwcCompanion && t.backing == t.anchorBacking);
                xmetal::a8xx::ImageSpec spec{};
                xmetal::a8xx::ImageLayout layout{};
                CHECK(attachmentSurface(t, spec, layout) && !layout.compressed);
                auto q = [dev newCommandQueue];
                auto submit = [&](bool clipped) {
                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.colorTexture = t;
                    rp.loadAction = MTLLoadActionClear;
                    rp.storeAction = MTLStoreActionStore;
                    if (clipped) rp.targetExtent = {1264, 2768};
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted);
                };
                submit(true);
                CHECK(!log.dpuqCalls && !log.mirrorCopies);
                submit(false);
                if (late) {
                    CHECK(log.dpuqCalls == 1 && !log.compImports && !log.mirrorCopies);
                    submit(false);
                }
                // A transient unsupported reply must not disable future probes.
                constexpr unsigned frames = 32;
                if (disabled || unknown) {
                    for (unsigned i = 1; i < frames; ++i) submit(false);
                    CHECK(log.events.waits == frames + 1 && !log.compImports && !log.mirrorCopies);
                    std::printf("UBWC policy %s stores=%u queries=%u\n", mode, frames, log.dpuqCalls);
                }
                const unsigned probes = disabled ? 0u : unknown ? frames : late ? 2u : 1u;
                CHECK(log.dpuqCalls == probes && log.compImports == imported &&
                      log.compMaps == imported && log.ubwcCalls == imported && log.mirrorCopies == paired);
                CHECK(bool(t.ubwcCompanion) == paired && t.backing == t.anchorBacking);
                CHECK(t.bytesPerRow == 5120 && t.allocatedSize == 14192640);
                if (paired) CHECK(t.ubwcCompanion.allocatedSize == 0xDAE000u);
            }
            CHECK(!dev.session->close() && log.frees == 1 && log.compFrees == imported && !IOSurfaceGetUseCount(s));
            CFRelease(s);
        }
    }
    // Kill switch XMETAL_DPU_UBWC=0 disables companion allocation and metadata probes.
    {
        const char *prev = std::getenv("XMETAL_DPU_UBWC");
        std::string saved = prev ? prev : "";
        const bool hadPrev = prev != nullptr;
        CHECK(!setenv("XMETAL_DPU_UBWC", "0", 1));
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241u, false, false, 4, kIOMapRealTimeCache);
        Log log;
        auto dev = open(log, s, "ubwc-ok");
        @autoreleasepool {
            auto d = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, true, true, MTLTextureUsageRenderTarget);
            auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(t && ![t prepareUbwcCompanion] && !log.dpuqCalls && !log.compImports && !log.ubwcCalls);
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
        CFRelease(s);
        if (hadPrev) CHECK(!setenv("XMETAL_DPU_UBWC", saved.c_str(), 1));
        else CHECK(!unsetenv("XMETAL_DPU_UBWC"));
    }
    // Negative eligibility checks: non-drawable, ShaderRead, wrong size, and staged surface.
    {
        struct NegCase { size_t width, height, row, alloc; bool drawable, fbOnly; MTLTextureUsage usage; };
        const NegCase neg[] = {
            {1272, 2772, 5120, 14192640, false, false, MTLTextureUsageRenderTarget},
            {1272, 2772, 5120, 14192640, true, false, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {1272, 483, 5120, 2478080, true, true, MTLTextureUsageRenderTarget},
            {1272, 2772, 5088, 14103936, true, true, MTLTextureUsageRenderTarget},
        };
        for (const auto &c : neg) {
            auto s = makeImage(c.width, c.height, c.row, c.alloc, 0, 0x42475241u, false, false, 4,
                               c.row == 5088 ? kIOSurfaceMapDefaultCache : kIOMapRealTimeCache);
            Log log;
            auto dev = open(log, s, "ubwc-ok");
            @autoreleasepool {
                auto d = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, c.width, c.height, c.drawable, c.fbOnly, c.usage);
                auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(t && ![t prepareUbwcCompanion] && !log.dpuqCalls && !log.compImports && !log.ubwcCalls);
            }
            CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
            CFRelease(s);
        }
    }
    // QuartzCore backboardd display framebuffer: drawable=false, fbOnly=true, usage=RT|SR,
    // late DPUQ followed by MTLLoadActionLoad, and framebufferOnly=false renderView alias sharing.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241u, false, false, 4, kIOMapRealTimeCache);
        CHECK(s);
        Log log;
        auto dev = open(log, s, "ubwc-late");
        @autoreleasepool {
            auto d = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, true,
                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(t && t.ubwcDrawable && !t.ubwcCompanion);
            auto q = [dev newCommandQueue];
            auto submitWithLoad = [&](xMetalTexture *target, MTLLoadAction action) {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = target;
                rp.loadAction = action;
                rp.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted);
            };
            submitWithLoad(t, MTLLoadActionClear);
            CHECK(log.dpuqCalls == 1 && !log.compImports && !log.mirrorCopies);
            log.allowStandaloneMirror = true;
            submitWithLoad(t, MTLLoadActionLoad);
            log.allowStandaloneMirror = false;
            CHECK(log.dpuqCalls == 2 && log.compImports == 1 && log.compMaps == 1 &&
                  log.ubwcCalls == 1 && log.mirrorCopies == 1 && t.ubwcCompanion);
            auto aliasDesc = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, false,
                                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto alias = [dev newTextureWithDescriptor:aliasDesc iosurface:s plane:0];
            CHECK(alias && alias.ubwcStorage == t.ubwcStorage && alias.ubwcCompanion == t.ubwcCompanion &&
                  log.imports == 1);
            log.allowStandaloneMirror = true;
            submitWithLoad(alias, MTLLoadActionLoad);
            log.allowStandaloneMirror = false;
            CHECK(log.compImports == 1 && log.mirrorCopies == 2);
        }
        CHECK(!dev.session->close() && log.frees == 1 && log.compFrees == 1 && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    // QuartzCore renderView alias bootstrapping companion before framebufferOnly target renders.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241u, false, false, 4, kIOMapRealTimeCache);
        CHECK(s);
        Log log;
        auto dev = open(log, s, "ubwc-late");
        @autoreleasepool {
            auto d = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, true,
                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            auto aliasDesc = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, false,
                                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto alias = [dev newTextureWithDescriptor:aliasDesc iosurface:s plane:0];
            CHECK(t && alias && alias.ubwcStorage == t.ubwcStorage && alias.ubwcDrawable &&
                  !alias.ubwcCompanion && log.imports == 1);
            auto q = [dev newCommandQueue];
            auto submitWithLoad = [&](xMetalTexture *target, MTLLoadAction action) {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = target;
                rp.loadAction = action;
                rp.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted);
            };
            submitWithLoad(alias, MTLLoadActionClear);
            CHECK(log.dpuqCalls == 1 && !log.compImports && !log.mirrorCopies);
            log.allowStandaloneMirror = true;
            submitWithLoad(alias, MTLLoadActionLoad);
            log.allowStandaloneMirror = false;
            CHECK(alias.ubwcCompanion && t.ubwcCompanion == alias.ubwcCompanion &&
                  log.compImports == 1 && log.mirrorCopies == 1);
        }
        CHECK(!dev.session->close() && log.frees == 1 && log.compFrees == 1 && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    // Multi-attachment (a3: color0 scanout + 2 memoryless auxiliary targets) with partial-damage
    // targetExtent + MTLLoadActionLoad pairs on Frame 2 after late DPUQ and mirrors full 1272x2772.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241u, false, false, 4, kIOMapRealTimeCache);
        CHECK(s);
        Log log;
        auto dev = open(log, s, "ubwc-late");
        @autoreleasepool {
            auto d = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, true,
                                      MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto t = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            auto mem1Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                               width:1272 height:2772 mipmapped:NO];
            mem1Desc.storageMode = MTLStorageModeMemoryless;
            mem1Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem1 = [dev newTextureWithDescriptor:mem1Desc];
            auto mem2Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                               width:1272 height:2772 mipmapped:NO];
            mem2Desc.storageMode = MTLStorageModeMemoryless;
            mem2Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem2 = [dev newTextureWithDescriptor:mem2Desc];
            CHECK(t && t.ubwcDrawable && !t.ubwcCompanion && mem1 && mem2);
            auto q = [dev newCommandQueue];
            auto submitA3 = [&](xMetalTexture *target, MTLLoadAction action, bool clipped) {
                auto rp = [xMetalRenderPassDescriptor new];
                [rp setColorTexture:target resolveTexture:nil loadAction:action
                        storeAction:MTLStoreActionStore clearColor:MTLClearColorMake(0, 0, 0, 1) atIndex:0];
                [rp setColorTexture:mem1 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:1];
                [rp setColorTexture:mem2 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:2];
                if (clipped) rp.targetExtent = {1264, 2768};
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted);
            };
            submitA3(t, MTLLoadActionClear, true);
            CHECK(!log.dpuqCalls && !log.mirrorCopies);
            submitA3(t, MTLLoadActionLoad, true);
            CHECK(log.dpuqCalls == 1 && !log.compImports && !log.mirrorCopies);
            log.allowStandaloneMirror = true;
            submitA3(t, MTLLoadActionLoad, true);
            log.allowStandaloneMirror = false;
            CHECK(log.dpuqCalls == 2 && log.compImports == 1 && log.compMaps == 1 &&
                  log.ubwcCalls == 1 && log.mirrorCopies == 1 && t.ubwcCompanion);
            auto aliasDesc = makeDrawableDesc(MTLPixelFormatBGRA8Unorm, 1272, 2772, false, false,
                                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            auto alias = [dev newTextureWithDescriptor:aliasDesc iosurface:s plane:0];
            CHECK(alias && alias.ubwcStorage == t.ubwcStorage && alias.ubwcCompanion == t.ubwcCompanion &&
                  log.imports == 1);
            log.allowStandaloneMirror = true;
            submitA3(alias, MTLLoadActionLoad, true);
            log.allowStandaloneMirror = false;
            CHECK(log.compImports == 1 && log.mirrorCopies == 2);
        }
        CHECK(!dev.session->close() && log.frees == 1 && log.compFrees == 1 && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    std::puts("PASS IOSurface linear anchor and UBWC mirror packets (ok/late/notfound/pair-fail/clipped/kill-switch/quartzcore/a3-partial-load)");
}
#endif

void clippedIOSurfaceClear()
{
    using namespace xmetal::a8xx;
    constexpr uint32_t height = 128, pitch = 5120;
    constexpr size_t bytes = pitch * height;
    for (uint32_t width : {1272u, 1280u}) {
        auto raw = makeImage(width, height, pitch, bytes);
        CHECK(raw);
        for (auto format : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB}) {
            Log log;
            auto dev = open(log, raw);
            @autoreleasepool {
                auto td = targetDescriptor(width, height);
                td.pixelFormat = format;
                td.usage |= MTLTextureUsageShaderRead;
                auto image = [dev newTextureWithDescriptor:td iosurface:raw plane:0];
                CHECK(image && log.imports == 1 && log.maps == 1);
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = image;
                pass.loadAction = MTLLoadActionClear;
                pass.storeAction = MTLStoreActionStore;
                pass.clearColor = MTLClearColorMake(1, 0, 0, 1);
                // Full surface and nonzero damage extending to the same edge.
                for (bool damage : {false, true}) {
                    const uint32_t x = damage ? 16 : 0, y = damage ? 4 : 0;
                    if (damage) pass.renderArea = MTLRegionMake2D(x, y, width-x, height-y);
                    auto scope = renderScope(pass, dev);
                    CHECK(scope && scope->pass.mode == RenderMode::Gmem);
                    const auto &spec = scope->pass.attachments[0].image;
                    CHECK(spec.preserveLinearPadding && !spec.exactLinearHeight && !spec.wholeBuffer);
                    PassPlan plan{};
                    CHECK(planPass(scope->pass, plan) && !plan.clippedStores);
                    const auto capacity = gmemCapacity(scope->pass, plan);
                    CHECK(capacity && plan.tiles.grid.width == 1 && plan.tiles.grid.height == 1);
                    RenderTargets targets{};
                    targets.color[0] = {image.backing->gpuAddress(), image.allocatedSize};
                    targets.clear[0] = scope->clear[0];
                    std::vector<uint32_t> words(capacity);
                    DrawStream stream{0x300000000ull, uint64_t(capacity)*4, capacity, 0};
                    uint32_t used = 0;
                    CHECK(emitGmem(scope->pass, targets, stream, words.data(), used));
                    unsigned blits = 0;
                    uint32_t tl = 0, br = 0, control = 0;
                    for (size_t i = 0; i < used;) {
                        const auto header = words[i++];
                        const bool registers = header >> 28 == 4;
                        const auto count = header & (registers ? 0x7f : 0x3fff);
                        CHECK(i+count <= used);
                        if (registers) {
                            const auto reg = (header >> 8) & 0x3ffff;
                            if (reg == 0x8500) control = words[i];
                            if (reg == 0x8505) {
                                CHECK(count == 2);
                                tl = words[i];
                                br = words[i+1];
                            }
                        } else if (((header >> 16) & 127) == 0x2c) {
                            CHECK(count == 1 && words[i] == 3 && (control & 0x10000));
                            CHECK(tl == (x | y << 16) && br == ((width-1) | (height-1) << 16));
                            ++blits;
                        }
                        i += count;
                    }
                    CHECK(blits == unsigned(width == 1272));
                }
            }
            CHECK(!dev.session->close() && log.frees == 1 && !IOSurfaceGetUseCount(raw));
        }
        CFRelease(raw);
    }
    std::puts("PASS direct BGRA/sRGB full and damage GMEM stores preserve IOSurface row padding");
}

enum class SurfaceElements { Declared, DefaultByte, SinglePlane };

void stagedHalfFloat(NSString *dir, const std::string &mode, size_t width, size_t row, size_t gpuPitch,
                     size_t height=springHeight, uint32_t cache=kIOSurfaceMapDefaultCache, size_t alloc=0,
                     SurfaceElements elements=SurfaceElements::Declared, IOSurfaceRef external=nullptr)
{
    const bool timeout = mode == "staged-timeout";
    const unsigned refused = mode == "staged-refused";
    const size_t span = row*height, bytes = alloc ? alloc : span, padded = gpuPitch*((height+3)&~size_t(3));
    if (external) CFRetain(external);
    auto s = external ? external : makeImage(width,height,row,bytes,0,0x52476841,elements==SurfaceElements::SinglePlane,
                       false,8,cache,elements!=SurfaceElements::Declared);
    CHECK(s && IOSurfaceGetBytesPerElement(s)==(elements==SurfaceElements::Declared ? 8 : 1));
    CHECK(IOSurfaceGetPlaneCount(s)==size_t(elements==SurfaceElements::SinglePlane));
    CHECK(IOSurfaceGetAllocSize(s) == bytes && IOSurfaceGetBytesPerRow(s) == row && IOSurfaceGetCacheMode(s)==cache);
    auto d = targetDescriptor(width,height);
    d.pixelFormat = MTLPixelFormatRGBA16Float;
    d.usage |= MTLTextureUsageShaderRead;
    Log log, second;
    Transport *ch = nullptr;
    auto dev = open(log,s,mode,&ch);
    CHECK(dev.session->concurrentWait() == (mode == "staged-async"));
    auto other = open(second,s);
    @autoreleasepool {
        if (cache == kIOMapRealTimeCache) CHECK(![dev newBufferWithIOSurface:s]);
        auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(image && image.iosurface == s && image.bytesPerRow == gpuPitch &&
              image.allocatedSize == ((padded+4095)&~size_t(4095)) && IOSurfaceGetUseCount(s) == 1);
        if (refused) {
            MTLTextureDescriptor *read = [d copy];
            read.usage = MTLTextureUsageShaderRead;
            auto alias = [dev newTextureWithDescriptor:read iosurface:s plane:0];
            CHECK(alias && alias.backing == image.backing && alias.bytesPerRow == gpuPitch &&
                  IOSurfaceGetUseCount(s) == 1 && log.events.allocations == 1);
            read.cpuCacheMode = MTLCPUCacheModeWriteCombined;
            CHECK(![dev newTextureWithDescriptor:read iosurface:s plane:0]);
        }
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        ch->gpu = image.backing->gpuAddress();
        auto cmd = triangle(dev,s,dir,false,image);
        const size_t visible = width*8;
        std::vector<uint8_t> expected(span,0x6d);
        auto fill = [&](uint8_t *data, size_t stride, unsigned bias) {
            for (size_t y=0;y<height;++y) std::memset(data+y*stride,y+bias,visible);
        };
        fill(expected.data(),row,1);
        CHECK(!IOSurfaceLock(s,0,nullptr));
        std::memcpy(IOSurfaceGetBaseAddress(s),expected.data(),span);
        CHECK(!IOSurfaceUnlock(s,0,nullptr));
        auto verify = [&] {
            CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
            CHECK(!std::memcmp(IOSurfaceGetBaseAddress(s),expected.data(),span));
            CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
        };
        const auto edge = MTLRegionMake2D(width-1,height-2,1,2);
        uint64_t source[2] = {0x1234,0x5678}, result[2] = {};
        [image replaceRegion:edge mipmapLevel:0 withBytes:source bytesPerRow:8];
        for (size_t y=0;y<2;++y) std::memcpy(expected.data()+(height-2+y)*row+visible-8,source+y,8);
        verify();
        [image getBytes:result bytesPerRow:8 fromRegion:edge mipmapLevel:0];
        CHECK(!std::memcmp(source,result,sizeof(source)));
        mustReject([&] { [image replaceRegion:MTLRegionMake2D(width,height-1,1,1)
                                 mipmapLevel:0 withBytes:source bytesPerRow:8]; });
        [cmd commit];
        log.wait(log.entered);
        CHECK(![other newTextureWithDescriptor:d iosurface:s plane:0] && !second.imports);
        auto bo = ch->host.translate(ch->gpu,padded,3);
        for (size_t y=0;y<height;++y)
            CHECK(!std::memcmp(bo+y*gpuPitch,expected.data()+y*row,visible));
        std::memset(bo,0xa5,padded);
        fill(bo,gpuPitch,77);
        verify();
        dispatch_semaphore_signal(log.leave);
        [cmd waitUntilCompleted];
        CHECK(cmd.submittedFence && log.inspections == 1 && log.imports == refused &&
              log.maps == refused && log.frees == refused);
        CHECK(timeout ? cmd.status == MTLCommandBufferStatusError && cmd.error :
                        cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        if (!timeout) fill(expected.data(),row,77);
        verify();
    }
    CHECK(bool(dev.session->close()) == timeout);
    if (!timeout) {
        CHECK(!IOSurfaceGetUseCount(s) && log.events.allocations == log.events.frees);
        @autoreleasepool { CHECK([other newTextureWithDescriptor:d iosurface:s plane:0]); }
        CHECK(!IOSurfaceGetUseCount(s) && second.imports == refused && second.frees == refused);
    }
    CHECK(!other.session->close());
    CFRelease(s);
    std::printf("PASS RGhA %zux%zu %s cache=%x, IOSurface pitch %zu, GPU pitch %zu, edge and padding intact\n",
                width,height,mode.c_str(),cache,row,gpuPitch);
}

void stagedBGRA(NSString *dir, const std::string &mode, size_t width, size_t height,
                size_t row, size_t gpuPitch, bool seedTamper = false, bool framebufferOnly = false,
                SurfaceElements elements=SurfaceElements::Declared, IOSurfaceRef external=nullptr,
                bool paddedTarget=false)
{
    const bool timeout = mode == "staged-timeout" || mode == "staged-server-timeout";
    const bool wc = external && IOSurfaceGetCacheMode(external) == kIOSurfaceMapWriteCombineCache;
    const bool rt = external && IOSurfaceGetCacheMode(external) == kIOMapRealTimeCache;
    const size_t rawSpan = row * height;
    const size_t span = external ? IOSurfaceGetAllocSize(external) : rawSpan;
    const size_t paddedRows = (height + 3) & ~size_t(3);
    const size_t padded = gpuPitch * paddedRows;
    if (external) CFRetain(external);
    auto s = external ? external : makeImage(width, height, row, span, 0, 0x42475241, elements==SurfaceElements::SinglePlane,
                       false, 4, kIOSurfaceMapDefaultCache, elements!=SurfaceElements::Declared);
    CHECK(s && IOSurfaceGetBytesPerElement(s)==(elements==SurfaceElements::Declared ? 4 : 1));
    CHECK(IOSurfaceGetPlaneCount(s)==size_t(elements==SurfaceElements::SinglePlane));
    CHECK((span == rawSpan || ((wc || rt) && span == ((rawSpan + 4095) & ~size_t(4095))) ||
           (paddedTarget && span == row * ((height + 15) & ~size_t(15)))) &&
          IOSurfaceGetAllocSize(s) == span && IOSurfaceGetBytesPerRow(s) == row);
    auto d = targetDescriptor(width, height);
    const bool tenBit = IOSurfaceGetPixelFormat(s)==0x6c313072;
    d.pixelFormat = tenBit ? MTLPixelFormatBGR10A2Unorm :
                    paddedTarget ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
    d.usage = paddedTarget ? MTLTextureUsageRenderTarget : MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (framebufferOnly) [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
    Log log, second;
    Transport *ch = nullptr;
    auto dev = open(log, s, mode, &ch);
    CHECK(dev.session->concurrentWait() == (mode == "staged-async"));
    auto other = open(second, s, "staged-server");
    @autoreleasepool {
        if (elements!=SurfaceElements::Declared) CHECK(![dev newBufferWithIOSurface:s]);
        auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(image && image.iosurface == s && image.bytesPerRow == gpuPitch &&
              image.allocatedSize == ((padded + 4095) & ~size_t(4095)) && IOSurfaceGetUseCount(s) == 1);
        CHECK(image.isFramebufferOnly == framebufferOnly);
        if (wc) CHECK(image.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      image.hazardTrackingMode == MTLHazardTrackingModeTracked && !log.imports && !log.maps);
        CHECK(image.usage == d.usage);
        if (rt) {
            const auto before = dev.currentAllocatedSize;
            auto view = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(view && view != image && view.backing == image.backing && view.iosurface == s);
            CHECK(view.hazardTrackingMode == MTLHazardTrackingModeTracked && view.bytesPerRow == gpuPitch &&
                  view.cpuCacheMode == MTLCPUCacheModeDefaultCache && view.usage == d.usage &&
                  dev.currentAllocatedSize == before && log.events.allocations == 1 && IOSurfaceGetUseCount(s) == 1);
            for (unsigned i = 0; i < 8; ++i) {
                MTLTextureDescriptor *bad = [d copy];
                switch (i) {
                    case 0: bad.hazardTrackingMode = MTLHazardTrackingModeUntracked; break;
                    case 1: bad.usage |= MTLTextureUsageShaderWrite; break;
                    case 2: bad.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB; break;
                    case 3: [(id<SurfaceDisplayFramebuffer>)bad setFramebufferOnly:YES]; break;
                    case 4: [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES]; break;
                    case 5: --bad.width; break;
                    case 6: bad.cpuCacheMode = MTLCPUCacheModeWriteCombined; break;
                    case 7: bad.usage = MTLTextureUsageRenderTarget; break;
                }
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            }
            CHECK(![other newTextureWithDescriptor:d iosurface:s plane:0] && !second.imports);
            mach_port_t port = IOSurfaceCreateMachPort(s);
            CHECK(port != MACH_PORT_NULL);
            IOSurfaceRef peer = IOSurfaceLookupFromMachPort(port);
            mach_port_deallocate(mach_task_self(),port);
            CHECK(peer && IOSurfaceGetID(peer) == IOSurfaceGetID(s));
            if (peer != s) CHECK(![dev newTextureWithDescriptor:d iosurface:peer plane:0]);
            CFRelease(peer);
            image = view;
        } else {
            CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        }
        MTLTextureDescriptor *readOnly = [d copy];
        readOnly.usage = MTLTextureUsageShaderRead;
        if (framebufferOnly) [(id<SurfaceDisplayFramebuffer>)readOnly setFramebufferOnly:NO];
        const auto before = dev.currentAllocatedSize;
        auto sample = [dev newTextureWithDescriptor:readOnly iosurface:s plane:0];
        CHECK(sample && sample.backing == image.backing && !sample.isFramebufferOnly &&
              sample.usage == MTLTextureUsageShaderRead && sample.bytesPerRow == gpuPitch);
        if (framebufferOnly || wc) {
            Session::Batch noSnapshot(*dev.session);
            uint32_t sentinel = 0x12345678;
            CHECK(!noSnapshot.readIndirect(image.backing, 0, sentinel));
            CHECK(!noSnapshot.readBuildInput(sample.backing, 0, &sentinel, sizeof(sentinel)));
            CHECK(sentinel == 0x12345678);
        }
        CHECK(dev.currentAllocatedSize == before && IOSurfaceGetUseCount(s) == 1);
        CHECK(![other newTextureWithDescriptor:readOnly iosurface:s plane:0]);
        ch->stagedExtent = image.allocatedSize;
        ch->gpu = image.backing->gpuAddress();
        auto cmd = triangle(dev, s, dir, false, image);
        const bool fail = timeout || seedTamper;
        __block unsigned scheduled = 0, presented = 0, completed = 0, trailing = 0;
        [cmd addScheduledHandler:^(xMetalCommandBuffer *command) {
            ++scheduled;
            CHECK(command.submittedFence == 1);
            if (fail) {
                CHECK(command.status == MTLCommandBufferStatusError && command.error);
            } else {
                CHECK(command.status == MTLCommandBufferStatusScheduled && !command.error);
                CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, nullptr));
                CHECK(*static_cast<uint8_t *>(IOSurfaceGetBaseAddress(s)) == 91);
                CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, nullptr));
            }
        }];
        auto drawable = [StagedDrawable new];
        drawable.onPresent = ^{ CHECK(scheduled == 1); ++presented; };
        [cmd presentDrawable:drawable];
        [cmd addCompletedHandler:^(xMetalCommandBuffer *command) {
            CHECK(command.submittedFence == 1);
            CHECK(command.status == (fail ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted));
            CHECK(scheduled == 1 && presented == unsigned(!fail));
            ++completed;
        }];
        auto tail = [cmd.commandQueue commandBuffer];
        [tail addScheduledHandler:^(xMetalCommandBuffer *) {
            CHECK(scheduled == 1);
            ++trailing;
        }];
        const size_t visible = width * 4;
        std::vector<uint8_t> expected(span, 0x6d);
        auto fill = [&](uint8_t *data, size_t strideBytes, unsigned bias) {
            for (size_t y = 0; y < height; ++y) std::memset(data + y * strideBytes, (y + bias) & 0xff, visible);
        };
        fill(expected.data(), row, 3);
        CHECK(!IOSurfaceLock(s, 0, nullptr));
        std::memcpy(IOSurfaceGetBaseAddress(s), expected.data(), span);
        CHECK(!IOSurfaceUnlock(s, 0, nullptr));
        auto verify = [&] {
            CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, nullptr));
            CHECK(!std::memcmp(IOSurfaceGetBaseAddress(s), expected.data(), span));
            CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, nullptr));
        };
        const auto edge = MTLRegionMake2D(width - 1, height - 2, 1, 2);
        uint32_t source[2] = {0x11223344u, 0x55667788u}, result[2] = {};
        if (framebufferOnly) {
            mustReject([&]{ [image replaceRegion:edge mipmapLevel:0 withBytes:source bytesPerRow:4]; });
            mustReject([&]{ [image getBytes:result bytesPerRow:4 fromRegion:edge mipmapLevel:0]; });
        } else {
            [image replaceRegion:edge mipmapLevel:0 withBytes:source bytesPerRow:4];
            for (size_t y = 0; y < 2; ++y)
                std::memcpy(expected.data() + (height - 2 + y) * row + visible - 4, source + y, 4);
            verify();
            [image getBytes:result bytesPerRow:4 fromRegion:edge mipmapLevel:0];
            CHECK(!std::memcmp(source, result, sizeof(source)));
        }
        [cmd commit];
        log.wait(log.entered);
        CHECK(cmd.status == MTLCommandBufferStatusCommitted && !cmd.submittedFence);
        [tail commit];
        CHECK(![other newTextureWithDescriptor:d iosurface:s plane:0] && !second.imports);
        auto bo = ch->host.translate(ch->gpu, padded, 3);
        for (size_t y = 0; y < height; ++y)
            CHECK(!std::memcmp(bo + y * gpuPitch, expected.data() + y * row, visible));
        std::memset(bo, 0xa5, padded);
        fill(bo, gpuPitch, 91);
        verify();
        if (seedTamper) {
            CHECK(!IOSurfaceLock(s, 0, nullptr));
            CHECK(!IOSurfaceUnlock(s, 0, nullptr));
        }
        dispatch_semaphore_signal(log.leave);
        [cmd waitUntilCompleted];
        [tail waitUntilCompleted];
        CHECK(cmd.submittedFence == 1 && log.inspections == 1 && !log.imports && !log.maps);
        CHECK(completed == 1 && trailing == 1 && tail.status == MTLCommandBufferStatusCompleted && !tail.error);
        CHECK(fail ? cmd.status == MTLCommandBufferStatusError && cmd.error :
                     cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        if (!fail) fill(expected.data(), row, 91);
        verify();
    }
    CHECK(bool(dev.session->close()) == timeout);
    if (!timeout) {
        CHECK(!IOSurfaceGetUseCount(s) && log.events.allocations == log.events.frees);
        @autoreleasepool { CHECK([other newTextureWithDescriptor:d iosurface:s plane:0]); }
        CHECK(!IOSurfaceGetUseCount(s) && !second.imports);
    }
    CHECK(!other.session->close());
    CFRelease(s);
    std::printf("PASS %s %zux%zu %s%s%s, IOSurface pitch %zu, GPU pitch %zu, padding intact\n",
                tenBit ? "l10r" : "BGRA", width, height, mode.c_str(), framebufferOnly ? "+fbOnly" : "",
                seedTamper ? "+seed-tamper" : "", row, gpuPitch);
}

// Check both real-time drawables and offscreen textures with 16-row padding.
// Buffer maps never include the tail of the latter.
void colorImportLayouts(NSString *dir)
{
    constexpr size_t pitch = 3648, allocated = pitch * 912;
    auto surface = makeImage(900,900,pitch,allocated);
    CHECK(surface && IOSurfaceGetAllocSize(surface) == 3326976);
    for (bool tamper : {false,true})
        stagedBGRA(dir,"staged-server",900,900,pitch,pitch,tamper,false,SurfaceElements::Declared,surface,true);
    {
        Log log;
        auto dev = open(log,surface,"staged-server");
        @autoreleasepool {
            for (int k = 0; k < 6; ++k) {
                auto d = targetDescriptor(900,900);
                d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
                if (k == 0) --d.width;
                if (k == 1) --d.height;
                if (k == 2) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
                if (k == 3) d.pixelFormat = MTLPixelFormatRGBA8Unorm;
                if (k == 4) d.usage = MTLTextureUsageUnknown;
                if (k == 5) [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
                CHECK(![dev newTextureWithDescriptor:d iosurface:surface plane:0]);
            }
            CHECK(![dev newBufferWithIOSurface:surface]);
        }
        CHECK(!log.imports && !log.maps && !log.events.allocations && !IOSurfaceGetUseCount(surface));
        CHECK(!dev.session->close());
    }
    CFRelease(surface);
    for (size_t bytes : {allocated - 4,allocated + 4,allocated + pitch}) {
        auto bad = makeImage(900,900,pitch,bytes);
        CHECK(bad);
        Log log;
        auto dev = open(log,bad,"staged-server");
        auto d = targetDescriptor(900,900);
        d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        CHECK(![dev newTextureWithDescriptor:d iosurface:bad plane:0]);
        CHECK(!log.imports && !log.maps && !log.events.allocations && !IOSurfaceGetUseCount(bad));
        CHECK(!dev.session->close());
        CFRelease(bad);
    }
    auto rt = makeImage(1272,2772,5120,14192640,0,0x42475241,false,false,4,kIOMapRealTimeCache);
    CHECK(rt && IOSurfaceGetCacheMode(rt) == kIOMapRealTimeCache);
    Log log;
    auto dev = open(log,rt,"async");
    @autoreleasepool {
        auto d = targetDescriptor(1272,2772);
        d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        d.usage = MTLTextureUsageUnknown;
        [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:NO];
        for (int k = 0; k < 5; ++k) {
            MTLTextureDescriptor *bad = [d copy];
            if (k == 0) [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:NO];
            if (k == 1) [(id<SurfaceDisplayFramebuffer>)bad setFramebufferOnly:YES];
            if (k == 2) bad.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            if (k == 3) bad.usage = MTLTextureUsageShaderWrite;
            if (k == 4) bad.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
            CHECK(![dev newTextureWithDescriptor:bad iosurface:rt plane:0]);
        }
        CHECK(!log.imports && !IOSurfaceGetUseCount(rt));
        auto image = [dev newTextureWithDescriptor:d iosurface:rt plane:0];
        CHECK(image && d.usage == MTLTextureUsageUnknown && image.iosurface == rt &&
              image.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) &&
              !image.isFramebufferOnly && image.pixelFormat == d.pixelFormat && image.bytesPerRow == 5120 &&
              image.cpuCacheMode == MTLCPUCacheModeWriteCombined);
        CHECK(log.imports == 1 && log.maps == 1 && !log.events.allocations);
        // The cached texture must not pin the pool between frames. Transport
        // checks one active use at both Submit and WaitFence.
        CHECK(!IOSurfaceGetUseCount(rt));
        for (unsigned frame = 1; frame <= 3; ++frame) {
            auto cmd = triangle(dev,rt,dir,true,image);
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == frame);
            CHECK(!IOSurfaceGetUseCount(rt) && image.iosurface == rt && !log.frees && log.imports == 1);
        }
    }
    CHECK(log.frees == 1 && !IOSurfaceGetUseCount(rt) && !dev.session->close());
    // Maps also requests explicit usage=5. Exercise the serial transport
    // with a paused fence, then reject a volatile frame and recover in place.
    Log serial;
    auto other = open(serial, rt, "sample");
    @autoreleasepool {
        auto d = targetDescriptor(1272,2772);
        d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:NO];
        auto image = [other newTextureWithDescriptor:d iosurface:rt plane:0];
        CHECK(image && !IOSurfaceGetUseCount(rt));
        uint32_t old = 0;
        for (bool resident : {true, false, true}) {
            auto cmd = triangle(other,rt,dir,true,image);
            CHECK(!IOSurfaceSetPurgeable(rt, resident ? kIOSurfacePurgeableNonVolatile :
                                                     kIOSurfacePurgeableVolatile, &old));
            [cmd commit];
            if (resident) {
                serial.wait(serial.entered);
                CHECK(IOSurfaceGetUseCount(rt) == 1 && !serial.frees);
                dispatch_semaphore_signal(serial.leave);
            }
            [cmd waitUntilCompleted];
            CHECK(resident ? cmd.status == MTLCommandBufferStatusCompleted && !cmd.error :
                              cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
            CHECK(image.iosurface == rt && !IOSurfaceGetUseCount(rt));
        }
    }
    CHECK(serial.inspections == 2 && serial.imports == 1 && serial.frees == 1 && !other.session->close());
    CFRelease(rt);
    std::puts("PASS BGRA8_sRGB drawable pool, serial and async retirement, volatile rejection and recovery");
}

// Page-aligned WC surfaces with 64B-aligned pitch take direct WC only when
// 4-row GMEM bounds fit inside allocSize; otherwise render targets smoothly
// degrade to 4-row-aligned stagedWC while ShaderRead stays zero-copy direct WC.
void stagedWriteCombined(NSString *dir)
{
    struct Shape { size_t width, height, row, bytes; bool directRT; };
    for (auto g : {Shape{518,518,2304,1196032,false}, Shape{1100,1146,4608,5283840,false},
                   Shape{61,63,256,16384,true}, Shape{1272,738,5120,3780608,false},
                   Shape{1272,738,5120,3784704,false}}) {
        auto s = makeImage(g.width,g.height,g.row,g.bytes,0,0x42475241,false,true);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOSurfaceMapWriteCombineCache &&
              IOSurfaceGetAllocSize(s) == g.bytes && IOSurfaceGetBytesPerRow(s) == g.row);
        Log log;
        auto dev = open(log,s,g.directRT ? "wc-ok" : "staged-server");
        @autoreleasepool {
            auto d = targetDescriptor(g.width,g.height);
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            CHECK(![dev newBufferWithIOSurface:s] && ![dev newTextureWithDescriptor:d iosurface:s plane:1]);
            for (unsigned k=0; k<3; ++k) {
                MTLTextureDescriptor *bad = [d copy];
                if (k==0) bad.usage = MTLTextureUsageShaderWrite;
                if (k==1) bad.storageMode = MTLStorageModePrivate;
                if (k==2) bad.usage = MTLTextureUsageUnknown;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            }
            if (g.directRT) {
                MTLTextureDescriptor *rtOnly = [d copy];
                rtOnly.usage = MTLTextureUsageRenderTarget;
                CHECK(![dev newTextureWithDescriptor:rtOnly iosurface:s plane:0]);
            }
            CHECK(!IOSurfaceGetUseCount(s));
            auto rt = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            if (g.directRT) {
                CHECK(rt && rt.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                      IOSurfaceGetUseCount(s) == 1 && log.imports == 1 && log.maps == 1);
            } else {
                CHECK(rt && rt.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      IOSurfaceGetUseCount(s) == 1 && !log.imports && !log.maps &&
                      rt.allocatedSize >= g.row * ((g.height + 3) & ~size_t(3)));
            }
            rt = nil;
        }
        CHECK(!dev.session->close() && log.frees == unsigned(g.directRT) && !IOSurfaceGetUseCount(s));
        // Read-only ShaderRead on page-aligned WC ALWAYS takes direct WC (never ReadOnly, never stagedWC).
        Log roLog;
        auto roDev = open(roLog,s,"wc-ok");
        @autoreleasepool {
            auto rd = targetDescriptor(g.width,g.height);
            rd.usage = MTLTextureUsageShaderRead;
            auto t = [roDev newTextureWithDescriptor:rd iosurface:s plane:0];
            CHECK(t && t.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                  roLog.imports == 1 && roLog.maps == 1 && IOSurfaceGetUseCount(s) == 1);
        }
        CHECK(!roDev.session->close() && roLog.frees == 1 && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    // Non-page-aligned WC surfaces still take the stagedWC fallback cleanly for usage=4/5/0x15 on BGRA8/RGBA8/RGBA16F.
    for (auto g : {Shape{61,63,256,16128,false}, Shape{518,518,2304,1193472,false}, Shape{1272,738,5120,3778560,false}}) {
        auto s = makeImage(g.width,g.height,g.row,g.bytes,0,0x42475241,false,true);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOSurfaceMapWriteCombineCache &&
              IOSurfaceGetAllocSize(s) == g.bytes);
        Log log;
        auto dev = open(log,s,"staged-server");
        @autoreleasepool {
            auto d = targetDescriptor(g.width,g.height);
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            for (unsigned k=0; k<4; ++k) {
                MTLTextureDescriptor *bad = [d copy];
                if (k==0) bad.cpuCacheMode = MTLCPUCacheModeWriteCombined;
                if (k==1) bad.hazardTrackingMode = MTLHazardTrackingModeUntracked;
                if (k==2) bad.pixelFormat = MTLPixelFormatBGR10A2Unorm;
                if (k==3) bad.usage = MTLTextureUsageShaderWrite;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            }
            for (MTLPixelFormat pf : {MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB})
            for (MTLTextureUsage u : {MTLTextureUsage(MTLTextureUsageRenderTarget),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                                      MTLTextureUsagePixelFormatView)}) @autoreleasepool {
                MTLTextureDescriptor *ok = [d copy];
                ok.pixelFormat = pf;
                ok.usage = u;
                auto t = [dev newTextureWithDescriptor:ok iosurface:s plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache && !log.imports && !log.maps &&
                      t.allocatedSize >= g.row * ((g.height + 3) & ~size_t(3)));
            }
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
        stagedBGRA(dir,"staged-server",g.width,g.height,g.row,g.row,false,true,SurfaceElements::Declared,s);
        CFRelease(s);
    }
    // RGBA8Unorm_sRGB WC odd-height surface also degrades cleanly via stagedWC.
    {
        auto sRgba = makeImage(61, 63, 256, 16128, 0, 0x52474241, false, true, 4);
        CHECK(sRgba && IOSurfaceGetCacheMode(sRgba) == kIOSurfaceMapWriteCombineCache);
        Log log;
        auto dev = open(log, sRgba, "staged-server");
        @autoreleasepool {
            for (MTLTextureUsage u : {MTLTextureUsage(MTLTextureUsageRenderTarget),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                                      MTLTextureUsagePixelFormatView)}) @autoreleasepool {
                auto td = targetDescriptor(61, 63);
                td.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
                td.usage = u;
                auto t = [dev newTextureWithDescriptor:td iosurface:sRgba plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache && !log.imports && !log.maps &&
                      t.allocatedSize >= 256 * 64);
            }
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(sRgba));
        CFRelease(sRgba);
    }
    // Non-WC (DefaultCache & RealTimeCache) 16 KiB page-tail odd-height and compact RGhA surfaces succeed via staged fallback;
    // slack >= 16 KiB remains rejected.
    {
        for (uint32_t cache : {uint32_t(kIOSurfaceMapDefaultCache), uint32_t(kIOMapRealTimeCache)}) @autoreleasepool {
            // 1272x738 BGRA (span=3778560, 16 KiB rounded=3784704, slack=6144; direct fails 4-row GMEM coverage -> staged fallback).
            auto sOdd = makeImage(1272, 738, 5120, 3784704, 0, 0x42475241, false, false, 4, cache);
            CHECK(sOdd && IOSurfaceGetAllocSize(sOdd) == 3784704);
            Log logOdd;
            auto devOdd = open(logOdd, sOdd, "staged-server");
            @autoreleasepool {
                auto td = targetDescriptor(1272, 738);
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                auto t = [devOdd newTextureWithDescriptor:td iosurface:sOdd plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache && !logOdd.imports && !logOdd.maps &&
                      t.allocatedSize >= 5120 * 740);
            }
            CHECK(!devOdd.session->close() && !IOSurfaceGetUseCount(sOdd));
            CFRelease(sOdd);

            // 1272x485 RGhA (pitch=10176, span=4935360, 16 KiB rounded=4947968, slack=12608 -> staged fallback).
            auto sHalf = makeImage(1272, 485, 10176, 4947968, 0, 0x52476841, false, false, 8, cache);
            CHECK(sHalf && IOSurfaceGetAllocSize(sHalf) == 4947968);
            Log logHalf;
            auto devHalf = open(logHalf, sHalf, "staged-server");
            @autoreleasepool {
                auto td = targetDescriptor(1272, 485);
                td.pixelFormat = MTLPixelFormatRGBA16Float;
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                auto t = [devHalf newTextureWithDescriptor:td iosurface:sHalf plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache && !logHalf.imports && !logHalf.maps &&
                      t.bytesPerRow == 10240 && t.allocatedSize >= 10240 * 488);
            }
            CHECK(!devHalf.session->close() && !IOSurfaceGetUseCount(sHalf));
            CFRelease(sHalf);

            // Negative: slack >= 16384 (3778560 + 18432 = 3796992) MUST be rejected.
            auto sTooBig = makeImage(1272, 738, 5120, 3796992, 0, 0x42475241, false, false, 4, cache);
            CHECK(sTooBig);
            Log logBad;
            auto devBad = open(logBad, sTooBig, "staged-server");
            @autoreleasepool {
                auto td = targetDescriptor(1272, 738);
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                CHECK(![devBad newTextureWithDescriptor:td iosurface:sTooBig plane:0]);
            }
            CHECK(!logBad.imports && !IOSurfaceGetUseCount(sTooBig) && !devBad.session->close());
            CFRelease(sTooBig);
        }
        // Compact 1272x2772 RGhA (pitch=10176, 16 KiB rounded=28213248, slack=5376):
        // DefaultCache direct zero-copy ("ok") + staged fallback ("staged-server" read-only),
        // and RealTimeCache direct ("ok") + BoMap refusal staged fallback ("staged-refused").
        {
            auto sCompact = makeImage(1272, 2772, 10176, 28213248, 0, 0x52476841, false, false, 8);
            CHECK(sCompact && IOSurfaceGetAllocSize(sCompact) == 28213248);
            for (const bool direct : {true, false}) @autoreleasepool {
                Log logC;
                auto devC = open(logC, sCompact, direct ? "ok" : "staged-server");
                @autoreleasepool {
                    auto td = targetDescriptor(1272, 2772);
                    td.pixelFormat = MTLPixelFormatRGBA16Float;
                    td.usage = direct ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget)
                                      : MTLTextureUsageShaderRead;
                    auto t = [devC newTextureWithDescriptor:td iosurface:sCompact plane:0];
                    CHECK(t && t.iosurface == sCompact);
                    if (direct) CHECK(logC.imports == 1 && logC.maps == 1 && t.bytesPerRow == 10176);
                    else CHECK(!logC.imports && !logC.maps && t.bytesPerRow == 10240);
                }
                CHECK(!devC.session->close() && !IOSurfaceGetUseCount(sCompact));
            }
            CFRelease(sCompact);

            auto sCompactRT = makeImage(1272, 2772, 10176, 28213248, 0, 0x52476841, false, false, 8, kIOMapRealTimeCache);
            CHECK(sCompactRT && IOSurfaceGetAllocSize(sCompactRT) == 28213248);
            for (const std::string mode : {"ok", "staged-refused"}) @autoreleasepool {
                Log logC;
                auto devC = open(logC, sCompactRT, mode);
                @autoreleasepool {
                    auto td = targetDescriptor(1272, 2772);
                    td.pixelFormat = MTLPixelFormatRGBA16Float;
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                    auto t = [devC newTextureWithDescriptor:td iosurface:sCompactRT plane:0];
                    CHECK(t && t.iosurface == sCompactRT && logC.imports == 1 && logC.maps == 1);
                    CHECK(t.bytesPerRow == (mode == "ok" ? 10176u : 10240u));
                }
                CHECK(!devC.session->close() && !IOSurfaceGetUseCount(sCompactRT));
            }
            CFRelease(sCompactRT);
        }
    }
    // RGBA16Float odd-height WC IOSurface also degrades cleanly to 4-row-aligned stagedWC for usage=4/5/0x15.
    {
        auto s16 = makeImage(1272, 483, 10176, 4915200, 0, 0x52476841, false, true, 8);
        CHECK(s16 && IOSurfaceGetCacheMode(s16) == kIOSurfaceMapWriteCombineCache);
        Log log;
        auto dev = open(log, s16, "staged-server");
        @autoreleasepool {
            for (MTLTextureUsage u : {MTLTextureUsage(MTLTextureUsageRenderTarget),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
                                      MTLTextureUsage(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                                      MTLTextureUsagePixelFormatView)}) @autoreleasepool {
                auto td = targetDescriptor(1272, 483);
                td.pixelFormat = MTLPixelFormatRGBA16Float;
                td.usage = u;
                auto t = [dev newTextureWithDescriptor:td iosurface:s16 plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache && !log.imports && !log.maps &&
                      t.bytesPerRow == 10240 && t.allocatedSize >= 10240 * 484);
            }
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s16));
        CFRelease(s16);
    }
    std::puts("PASS WC direct zero-copy (4-row covered) + odd-height stagedWC (BGRA8/RGBA8/RGBA16F usage=4/5/0x15)");
}

// Verify boot143 zero-copy linear sampling (1272x483 usage=1 with strict aliasClass),
// exactLinearHeight render targets (SYSMEM / GMEM Clear+clippedStore / GMEM Load rejection),
// 16 KiB page-tail direct RT, and hardwareFifo publishDirect async pipelining.
void boot143ZeroCopyAndAsyncPipelining(NSString *dir)
{
    struct MultiFifoChannel final : Channel {
        std::mutex mutex;
        std::condition_variable progress;
        Events events;
        HostChannel host{events};
        bool flex = false;
        bool fifo = true;
        bool rwCoherent = true;
        unsigned credits = 0, highWater = 0;
        uint64_t nextHandle = UINT64_C(0x200000000);
        struct Imported { uintptr_t base; size_t bytes; uint32_t mapReserved; uint32_t perms; uint64_t va; };
        std::map<uint64_t, Imported> imports;
        struct Job { uint64_t fence; NativeAdrenoAbiSubmit ibs; };
        std::deque<Job> jobs;
        unsigned importCount = 0, mapCount = 0, freeCount = 0;
        size_t lastImportBytes = 0;
        IOReturn importStatus = kIOReturnSuccess, mapStatus = kIOReturnSuccess;
        uint32_t lastMapReserved = 0, lastMapPerms = 0;

        MultiFifoChannel(bool useFlex, bool useRw, bool useFifo)
            : flex(useFlex), fifo(useFifo), rwCoherent(useRw)
        {
            host.allowBatch = true;
            host.device.va_size = 128u << 20;
            host.params.max_bo_bytes = 32u << 20;
            if (rwCoherent) host.params.flags |= NativeAdrenoParamsImportRwCoherent;
            else host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        }
        bool concurrentWait() const override { return fifo; }
        bool hardwareFifo() const override { return fifo; }
        size_t flightWindow() const override { return fifo ? 4u : 3u; }
        IOReturn map(uint32_t t, void **p, uint64_t *len) override {
            std::lock_guard<std::mutex> g(mutex);
            return host.map(t, p, len);
        }
        IOReturn unmap(uint32_t t, void *p) override {
            std::lock_guard<std::mutex> g(mutex);
            return host.unmap(t, p);
        }
        IOReturn close() override {
            std::lock_guard<std::mutex> g(mutex);
            return host.close();
        }
        void allow(unsigned n) {
            std::lock_guard<std::mutex> g(mutex);
            credits += n;
            progress.notify_all();
        }
        void awaitSubmissions(unsigned n) {
            std::unique_lock<std::mutex> g(mutex);
            CHECK(progress.wait_for(g, std::chrono::seconds(5), [&] { return events.submissions >= n; }));
        }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
            std::unique_lock<std::mutex> g(mutex);
            if (method == NativeAdrenoMethodQuery) {
                auto r = host.call(method, in, n, out, m);
                if (!r && flex && out && m == sizeof(NativeAdrenoAbiParams))
                    static_cast<NativeAdrenoAbiParams *>(out)->flags |= abi::ParamsSubmitManifestFlex;
                return r;
            }
            if (method == NativeAdrenoMethodBoImport) {
                NativeAdrenoAbiBoImport req{};
                CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoAllocReply));
                std::memcpy(&req, in, sizeof(req));
                const uint64_t h = ++nextHandle;
                lastImportBytes = req.bytes;
                ++importCount;
                if (importStatus) return importStatus;
                imports[h] = {req.address, req.bytes, 0, 0, 0};
                NativeAdrenoAbiBoAllocReply rep{h};
                std::memcpy(out, &rep, sizeof(rep));
                return kIOReturnSuccess;
            }
            if (method == NativeAdrenoMethodBoMap) {
                NativeAdrenoAbiBoMap req{};
                CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoMapReply));
                std::memcpy(&req, in, sizeof(req));
                auto it = imports.find(req.handle);
                if (it != imports.end()) {
                    it->second.mapReserved = req.reserved;
                    it->second.perms = req.permissions;
                    it->second.va = req.iova;
                    lastMapReserved = req.reserved;
                    lastMapPerms = req.permissions;
                    ++mapCount;
                    if (mapStatus) return mapStatus;
                    NativeAdrenoAbiBoMapReply rep{req.iova};
                    std::memcpy(out, &rep, sizeof(rep));
                    return kIOReturnSuccess;
                }
            }
            if (method == NativeAdrenoMethodBoFree) {
                NativeAdrenoAbiBoFree req{};
                CHECK(in && n == sizeof(req));
                std::memcpy(&req, in, sizeof(req));
                if (imports.erase(req.handle)) {
                    ++freeCount;
                    return kIOReturnSuccess;
                }
            }
            if (method == NativeAdrenoMethodSubmit) {
                auto r = host.call(method, in, n, out, m);
                if (!r) {
                    host.busy = false;
                    const uint64_t f = static_cast<NativeAdrenoAbiSubmitReply *>(out)->fence;
                    jobs.push_back({f, host.batch});
                    highWater = std::max(highWater, unsigned(jobs.size()));
                    progress.notify_all();
                }
                return r;
            }
            if (method == NativeAdrenoMethodWaitFence) {
                NativeAdrenoAbiWaitFence req{};
                CHECK(in && n == sizeof(req));
                std::memcpy(&req, in, sizeof(req));
                CHECK(progress.wait_for(g, std::chrono::seconds(5), [&] { return credits > 0; }));
                --credits;
                ++events.waits;
                while (!jobs.empty() && jobs.front().fence <= req.fence) jobs.pop_front();
                progress.notify_all();
                return kIOReturnSuccess;
            }
            if (method == NativeAdrenoMethodSetMetadata) return kIOReturnUnsupported;
            return host.call(method, in, n, out, m);
        }
    };

    // A. backboardd 1272x483 usage=1 directLinearSampleLayoutOK + strict aliasClass alignment.
    {
        struct SampleCase { uint32_t fourcc; MTLPixelFormat fmt; size_t pixel, row, alloc; uint32_t cache; uint32_t expFlag; uint32_t expPerms; };
        const SampleCase cases[] = {
            // DefaultCache + Flex -> ReadOnly coherent (permissions=1, reserved=0).
            {0x42475241, MTLPixelFormatBGRA8Unorm, 4, 5120, 2473984, kIOSurfaceMapDefaultCache,
             0u, 1},
            // WriteCombineCache (0x400) + Flex -> WriteCombined (NEVER ReadOnly!).
            {0x42475241, MTLPixelFormatBGRA8Unorm, 4, 5120, 2473984, kIOSurfaceMapWriteCombineCache,
             xmetal::driver::abi::MapRequireWriteCombinedImport, 3},
            // RealTimeCache (0x700) + Flex -> Uncached (NEVER ReadOnly!).
            {0x42475241, MTLPixelFormatBGRA8Unorm, 4, 5120, 2473984, kIOMapRealTimeCache,
             NativeAdrenoMapFlagRequireUncached, 3},
            // 8B RGBA16Float 1272x483 with 64B-mod-128 pitch (10176) + Flex -> ReadOnly coherent.
            {0x52476841, MTLPixelFormatRGBA16Float, 8, 10176, 4915200, kIOSurfaceMapDefaultCache,
             0u, 1},
            // Large page-tail slack (>= 16 KiB) still allowed for read-only ShaderRead sampling.
            {0x42475241, MTLPixelFormatBGRA8Unorm, 4, 5120, 2473984 + 32768, kIOSurfaceMapDefaultCache,
             0u, 1},
        };
        for (const auto &c : cases) {
            auto s = makeImage(1272, 483, c.row, c.alloc, 0, c.fourcc, false, false, c.pixel, c.cache);
            CHECK(s && IOSurfaceGetCacheMode(s) == c.cache);
            auto ch = std::make_unique<MultiFifoChannel>(true, false, false);
            auto *raw = ch.get();
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:c.fmt width:1272 height:483 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead;
                auto t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
                CHECK(t && raw->importCount == 1 && raw->mapCount == 1);
                CHECK(raw->lastMapReserved == c.expFlag && raw->lastMapPerms == c.expPerms);
            }
            const unsigned frees = raw->freeCount;
            CHECK(frees == 1 && !dev.session->close() && !IOSurfaceGetUseCount(s));
            CFRelease(s);
        }
    }

    // A2. Partial-tail 1272x738 (alloc=3778560, 3778560 % 4096 == 2048):
    //     - usage=1 WC (0x400) imports directly as WC with page-rounded tail bytes (zero CPU copy).
    //     - usage=1 WC falls back cleanly to stagedWC when BoImport or BoMap refuses.
    //     - usage=1 DefaultCache BGRA/RGBA with Flex imports directly as ReadOnly with tail bytes.
    //     - usage=5 WC (RT|SR, WebKit.GPU) still stays stagedWC (directRenderLayoutOK untouched).
    //     - directReadOnlyTailPageBounds rejects an uncovered/unreadable tail page cleanly.
    {
        const size_t granule = size_t(getpagesize());
        const size_t tailBytes = (3778560u + granule - 1u) & ~(granule - 1u);
        auto sWc = makeImage(1272, 738, 5120, 3778560, 0, 0x42475241, false, true, 4);
        CHECK(sWc && IOSurfaceGetCacheMode(sWc) == kIOSurfaceMapWriteCombineCache &&
              IOSurfaceGetAllocSize(sWc) == 3778560);
        // Direct WC zero-copy for usage=1.
        {
            auto ch = std::make_unique<MultiFifoChannel>(true, false, false);
            auto *raw = ch.get();
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                             width:1272 height:738 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead;
                auto t = [dev newTextureWithDescriptor:td iosurface:sWc plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                      raw->importCount == 1 && raw->mapCount == 1 &&
                      raw->lastImportBytes == tailBytes &&
                      raw->lastMapReserved == xmetal::driver::abi::MapRequireWriteCombinedImport &&
                      raw->lastMapPerms == 3);
            }
            CHECK(raw->freeCount == 1 && !dev.session->close() && !IOSurfaceGetUseCount(sWc));
        }
        // BoImport and BoMap refusals fall back cleanly to stagedWC.
        for (bool failMap : {false, true}) {
            auto ch = std::make_unique<MultiFifoChannel>(true, false, false);
            auto *raw = ch.get();
            if (failMap) raw->mapStatus = kIOReturnUnsupported;
            else raw->importStatus = kIOReturnUnsupported;
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                             width:1272 height:738 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead;
                auto t = [dev newTextureWithDescriptor:td iosurface:sWc plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      raw->importCount == 1 && raw->mapCount == unsigned(failMap) &&
                      t.allocatedSize >= 5120u * 740u);
            }
            CHECK(raw->freeCount == unsigned(failMap) && !dev.session->close() && !IOSurfaceGetUseCount(sWc));
        }
        // usage=5 WC stays stagedWC (never imports partial tail for render target).
        {
            auto ch = std::make_unique<MultiFifoChannel>(true, false, false);
            auto *raw = ch.get();
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
            @autoreleasepool {
                auto td = targetDescriptor(1272, 738);
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                auto t = [dev newTextureWithDescriptor:td iosurface:sWc plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      !raw->importCount && !raw->mapCount &&
                      t.allocatedSize >= 5120u * 740u);
            }
            CHECK(!raw->freeCount && !dev.session->close() && !IOSurfaceGetUseCount(sWc));
        }
        CFRelease(sWc);
        // DefaultCache partial-tail BGRA/RGBA usage=1 with Flex maps directly as ReadOnly.
        for (auto pair : {std::pair{uint32_t(0x42475241), MTLPixelFormatBGRA8Unorm},
                          std::pair{uint32_t(0x52474241), MTLPixelFormatRGBA8Unorm}}) {
            auto sDef = makeImage(1272, 738, 5120, 3778560, 0, pair.first, false, false, 4, kIOSurfaceMapDefaultCache);
            CHECK(sDef);
            auto ch = std::make_unique<MultiFifoChannel>(true, false, false);
            auto *raw = ch.get();
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pair.second
                                                                             width:1272 height:738 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead;
                auto t = [dev newTextureWithDescriptor:td iosurface:sDef plane:0];
                CHECK(t && t.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                      raw->importCount == 1 && raw->mapCount == 1 &&
                      raw->lastImportBytes == tailBytes &&
                      raw->lastMapReserved == 0u && raw->lastMapPerms == 1u);
            }
            CHECK(raw->freeCount == 1 && !dev.session->close() && !IOSurfaceGetUseCount(sDef));
            CFRelease(sDef);
        }
#if defined(XMETAL_FDL) && !defined(XMETAL_DRIVER_BUNDLE)
        // Uncovered tail page rejection check (PROT_NONE second page must be rejected).
        {
            void *two = mmap(nullptr, granule * 2, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
            CHECK(two != MAP_FAILED);
            CHECK(!mprotect(two, granule * 2, PROT_READ | PROT_WRITE));
            size_t out = 0;
            CHECK(xMetalTestTailPageBounds(uintptr_t(two), granule + 2048u, granule, &out) && out == granule * 2);
            CHECK(!xMetalTestTailPageBounds(uintptr_t(two) + 4096u, 2048u, granule, &out) || granule == 4096u);
            CHECK(!mprotect(static_cast<uint8_t *>(two) + granule, granule, PROT_NONE));
            CHECK(!xMetalTestTailPageBounds(uintptr_t(two), granule + 2048u, granule, &out));
            CHECK(!munmap(two, granule * 2));
        }
#endif
    }

    // B. 1272x483 WC IOSurface (usage=5 & usage=0x15):
    //    - allocSize=2473984 (lacks 4-row coverage) smoothly degrades to 4-row-aligned stagedWC so
    //      newTextureViewWithPixelFormat: (preserving isIOSurfaceBacked & displayShaderRead) +
    //      Memoryless color1/color2 + MTLLoadActionLoad + mid-pass barrier ALL succeed (zero 0xe00002c2!).
    //    - allocSize=2478080 (covers 4 rows) takes zero-copy direct WC and passes GMEM Load.
    //    - Plus 16 KiB page-tail direct RT (< 16384 accepted, 16384 rejected).
    {
        auto s = makeImage(1272, 483, 5120, 2473984, 0, 0x42475241, false, true, 4);
        auto sCov = makeImage(1272, 483, 5120, 2478080, 0, 0x42475241, false, true, 4);
        CHECK(s && sCov && IOSurfaceGetCacheMode(s) == kIOSurfaceMapWriteCombineCache &&
              IOSurfaceGetCacheMode(sCov) == kIOSurfaceMapWriteCombineCache);
        auto ch = std::make_unique<MultiFifoChannel>(true, false, true);
        auto *raw = ch.get();
        raw->allow(32);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [dev newCommandQueue];
        NSError *err = nil;
        NSString *rcPath = [dir stringByAppendingPathComponent:@"render-checks.metallib"];
        const bool hasRC = [[NSFileManager defaultManager] fileExistsAtPath:rcPath];
        auto lib = hasRC ? [dev newLibraryWithFile:rcPath error:&err] : nil;
        CHECK(!hasRC || (lib && !err));
        auto vs = hasRC ? [lib newFunctionWithName:@"airFullscreen"] : nil;
        auto fs = hasRC ? [lib newFunctionWithName:@"airQuadDepth"] : nil;
        CHECK(!hasRC || (vs && fs));
        @autoreleasepool {
            auto mem1Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                               width:1272 height:483 mipmapped:NO];
            mem1Desc.storageMode = MTLStorageModeMemoryless;
            mem1Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem1 = [dev newTextureWithDescriptor:mem1Desc];
            auto mem2Desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                               width:1272 height:483 mipmapped:NO];
            mem2Desc.storageMode = MTLStorageModeMemoryless;
            mem2Desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem2 = [dev newTextureWithDescriptor:mem2Desc];
            CHECK(mem1 && mem2);

            for (MTLTextureUsage u : {MTLTextureUsage(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget),
                                      MTLTextureUsage(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget |
                                                      MTLTextureUsagePixelFormatView)}) @autoreleasepool {
                auto td = targetDescriptor(1272, 483);
                td.usage = u;
                auto target = [dev newTextureWithDescriptor:td iosurface:s plane:0];
                CHECK(target && !raw->importCount && target.allocatedSize >= 5120 * 484 &&
                      target.isIOSurfaceBacked && target.displayShaderRead);

                xMetalTexture *rtTex = target;
                MTLPixelFormat rtFmt = MTLPixelFormatBGRA8Unorm;
                if (u & MTLTextureUsagePixelFormatView) {
                    auto srgbView = [target newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
                    CHECK(srgbView && srgbView.isIOSurfaceBacked && srgbView.displayShaderRead);
                    rtTex = srgbView;
                    rtFmt = MTLPixelFormatBGRA8Unorm_sRGB;
                }

                auto rp = [xMetalRenderPassDescriptor new];
                [rp setColorTexture:rtTex resolveTexture:nil loadAction:MTLLoadActionLoad
                        storeAction:MTLStoreActionStore clearColor:MTLClearColorMake(0, 0, 0, 1) atIndex:0];
                [rp setColorTexture:mem1 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:1];
                [rp setColorTexture:mem2 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:2];
                auto sc = renderScope(rp, dev);
                CHECK(sc && sc->pass.mode == xmetal::a8xx::RenderMode::Gmem &&
                      !sc->pass.attachments[0].image.exactLinearHeight);
                if (hasRC) {
                    auto pd3 = [MTLRenderPipelineDescriptor new];
                    pd3.colorAttachments[0].pixelFormat = rtFmt;
                    pd3.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
                    pd3.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
                    pd3.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
                    pd3.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
                    auto pso3 = [dev newRenderPipelineStateWithDescriptor:pd3 vertexFunction:vs
                                                         fragmentFunction:fs error:&err];
                    CHECK(pso3 && !err);
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    id<MTLRenderCommandEncoder> api = (id)enc;
                    [enc setRenderPipelineState:pso3];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [api memoryBarrierWithScope:MTLBarrierScopeTextures
                                    afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (cmd.error) std::fprintf(stderr, "1272x483 stagedWC+mem+barrier u=%lx err: %s\n",
                                                (unsigned long)u, cmd.error.description.UTF8String);
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
                }
            }

            // 4-row-covered 1272x483 WC IOSurface (bytes=2478080) takes zero-copy direct WC AND passes GMEM Load!
            {
                auto td = targetDescriptor(1272, 483);
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
                auto directTex = [dev newTextureWithDescriptor:td iosurface:sCov plane:0];
                CHECK(directTex && raw->importCount == 1 && raw->mapCount == 1 &&
                      raw->lastMapReserved == xmetal::driver::abi::MapRequireWriteCombinedImport &&
                      directTex.isIOSurfaceBacked && directTex.displayShaderRead);
                auto srgbDirect = [directTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
                CHECK(srgbDirect && srgbDirect.isIOSurfaceBacked && srgbDirect.displayShaderRead);
                auto rp = [xMetalRenderPassDescriptor new];
                [rp setColorTexture:srgbDirect resolveTexture:nil loadAction:MTLLoadActionLoad
                        storeAction:MTLStoreActionStore clearColor:MTLClearColorMake(0, 0, 0, 1) atIndex:0];
                [rp setColorTexture:mem1 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:1];
                [rp setColorTexture:mem2 resolveTexture:nil loadAction:MTLLoadActionDontCare
                        storeAction:MTLStoreActionDontCare clearColor:MTLClearColorMake(0, 0, 0, 0) atIndex:2];
                auto sc = renderScope(rp, dev);
                CHECK(sc && sc->pass.mode == xmetal::a8xx::RenderMode::Gmem);
                if (hasRC) {
                    auto pd3 = [MTLRenderPipelineDescriptor new];
                    pd3.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
                    pd3.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
                    pd3.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
                    pd3.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
                    pd3.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
                    auto pso3 = [dev newRenderPipelineStateWithDescriptor:pd3 vertexFunction:vs
                                                         fragmentFunction:fs error:&err];
                    CHECK(pso3 && !err);
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    [enc setRenderPipelineState:pso3];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
                }
            }
        }
        // B4: 16 KiB page-tail direct RT (< 16384 accepted, 16384 rejected).
        for (size_t slack : {size_t(4096), size_t(12288), size_t(16384)}) {
            auto ts = makeImage(64, 64, 256, 16384 + slack, 0, 0x42475241, false, true, 4);
            CHECK(ts);
            @autoreleasepool {
                auto td = targetDescriptor(64, 64);
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                auto tex = [dev newTextureWithDescriptor:td iosurface:ts plane:0];
                CHECK(bool(tex) == (slack < 16384));
            }
            CFRelease(ts);
        }
        q = nil; lib = nil;
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s) && !IOSurfaceGetUseCount(sCov));
        CFRelease(s);
        CFRelease(sCov);
    }

    // C. hardwareFifo publishDirect: default deferred until retirement (CPU-safe),
    //    opt-in XMETAL_FAST_DIRECT_PUBLISH=1 async depth >= 2, and conflictsSyncHostSurface (no false stall on direct WC).
    {
        auto s = makeImage(64, 64, 256, 16384, 0, 0x42475241, false, false, 4);
        CHECK(s);
        auto ch = std::make_unique<MultiFifoChannel>(false, true, true);
        auto *raw = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto dev = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [dev newCommandQueue];
        NSError *err = nil;
        auto lib = [dev newLibraryWithFile:[dir stringByAppendingPathComponent:@"screen.metallib"] error:&err];
        auto pd = [xMetalRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"canvas"];
        pd.fragmentFunction = [lib newFunctionWithName:@"resetColor"];
        pd.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        auto pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        CHECK(lib && pso && !err);

        @autoreleasepool {
            auto td = targetDescriptor(64, 64);
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            auto target = [dev newTextureWithDescriptor:td iosurface:s plane:0];
            CHECK(target && raw->importCount == 1);

            auto makeDraw = [&] {
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = target;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionStore;
                auto cmd = [q commandBuffer];
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                [enc setRenderPipelineState:pso];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                return cmd;
            };

            // Default mode: defer publishDirect seed bump until GPU retirement so cross-process CPU readers never see half-frames.
            const uint32_t beforeDefer = IOSurfaceGetSeed(s);
            auto cmd0 = makeDraw();
            [cmd0 commit];
            raw->awaitSubmissions(1);
            CHECK(IOSurfaceGetSeed(s) == beforeDefer && cmd0.status == MTLCommandBufferStatusCommitted);
            raw->allow(1);
            [cmd0 waitUntilCompleted];
            CHECK(!cmd0.error && IOSurfaceGetSeed(s) == beforeDefer + 1);

            // Opt-in fastDirectPublish: XMETAL_FAST_DIRECT_PUBLISH=1 enables submit-time seed bump & depth >= 2.
            setenv("XMETAL_FAST_DIRECT_PUBLISH", "1", 1);
            const uint32_t start = IOSurfaceGetSeed(s);
            __block uint32_t sched1 = 0, sched2 = 0;
            dispatch_semaphore_t gotSched1 = dispatch_semaphore_create(0);
            dispatch_semaphore_t gotSched2 = dispatch_semaphore_create(0);
            auto cmd1 = makeDraw();
            [cmd1 addScheduledHandler:^(xMetalCommandBuffer *) {
                sched1 = IOSurfaceGetSeed(s);
                dispatch_semaphore_signal(gotSched1);
            }];
            auto cmd2 = makeDraw();
            [cmd2 addScheduledHandler:^(xMetalCommandBuffer *) {
                sched2 = IOSurfaceGetSeed(s);
                dispatch_semaphore_signal(gotSched2);
            }];
            [cmd1 commit];
            [cmd2 commit];
            // Both must reach Submit and fire scheduledHandler BEFORE either fence retires (credits == 0)!
            raw->awaitSubmissions(3);
            CHECK(!dispatch_semaphore_wait(gotSched1, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL)));
            CHECK(!dispatch_semaphore_wait(gotSched2, dispatch_time(DISPATCH_TIME_NOW, 5000000000LL)));
            CHECK(raw->highWater >= 2 && raw->events.waits == 1);
            CHECK(sched1 >= start + 1 && sched2 == start + 2 && IOSurfaceGetSeed(s) == start + 2);
            raw->allow(2);
            [cmd1 waitUntilCompleted];
            [cmd2 waitUntilCompleted];
            unsetenv("XMETAL_FAST_DIRECT_PUBLISH");
            CHECK(!cmd1.error && !cmd2.error && IOSurfaceGetSeed(s) == start + 2); // No double publish on retire!
        }
        // conflictsSyncHostSurface: direct WC surface in-flight must NOT falsely stall a batch that also uses an unrelated staged surface.
        @autoreleasepool {
            auto sWc = makeImage(64, 64, 256, 16384, 0, 0x42475241, false, true, 4);
            auto sStaged = makeImage(61, 63, 256, 16128, 0, 0x42475241, false, false, 4);
            CHECK(sWc && sStaged);
            auto wcDesc = targetDescriptor(64, 64);
            wcDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            auto wcTex = [dev newTextureWithDescriptor:wcDesc iosurface:sWc plane:0];
            auto stDesc = targetDescriptor(61, 63);
            stDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            auto stTex = [dev newTextureWithDescriptor:stDesc iosurface:sStaged plane:0];
            CHECK(wcTex && stTex);
            const unsigned baseSubs = raw->events.submissions;
            raw->highWater = 0;
            // cmdA writes direct WC texture (held in flight); cmdB copies WC -> own buffer AND clears unrelated staged surface.
            auto rpA = [xMetalRenderPassDescriptor new];
            rpA.colorTexture = wcTex; rpA.loadAction = MTLLoadActionClear; rpA.storeAction = MTLStoreActionStore;
            auto cmdA = [q commandBuffer];
            auto encA = [cmdA renderCommandEncoderWithDescriptor:rpA];
            [encA setRenderPipelineState:pso];
            [encA drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [encA endEncoding];

            auto scratch = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
            auto cmdB = [q commandBuffer];
            auto blit = [cmdB blitCommandEncoder];
            [blit copyFromTexture:wcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(16,4,1) toBuffer:scratch destinationOffset:0
             destinationBytesPerRow:64 destinationBytesPerImage:0];
            [blit endEncoding];
            auto rpB = [xMetalRenderPassDescriptor new];
            rpB.colorTexture = stTex; rpB.loadAction = MTLLoadActionClear; rpB.storeAction = MTLStoreActionStore;
            auto encB = [cmdB renderCommandEncoderWithDescriptor:rpB];
            [encB setRenderPipelineState:pso];
            [encB drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [encB endEncoding];

            [cmdA commit];
            [cmdB commit];
            raw->awaitSubmissions(baseSubs + 2);
            CHECK(raw->highWater >= 2);
            raw->allow(2);
            [cmdA waitUntilCompleted];
            [cmdB waitUntilCompleted];
            CHECK(!cmdA.error && !cmdB.error);
            wcTex = nil; stTex = nil; scratch = nil; cmdA = nil; cmdB = nil;
            CFRelease(sWc);
            CFRelease(sStaged);
        }
        pso = nil; lib = nil; q = nil;
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    std::puts("PASS boot143 1272x483 directLinearSample (RO/WC/RT/8B), exactLinearHeight (SYSMEM/GMEM/OOB-reject), 16K tail, and hardwareFifo publishDirect depth>=2");
}

// CoreImage / IconRendering create smaller texture views on pooled 576x576
// BGRA8 and RGBA16F IOSurfaces with usage=7 (ShaderRead|ShaderWrite|RenderTarget).
void pooledSubDimensionViews()
{
    struct PoolSpec { uint32_t fourcc; MTLPixelFormat fmt; size_t pixel; size_t row; size_t bytes; };
    const PoolSpec specs[] = {
        {0x42475241, MTLPixelFormatBGRA8Unorm, 4, 2304, 1327104},
        {0x52476841, MTLPixelFormatRGBA16Float, 8, 4608, 2654208},
    };
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    for (const auto &sp : specs) {
        auto s = makeImage(576, 576, sp.row, sp.bytes, 0, sp.fourcc, false, false, sp.pixel);
        CHECK(s && IOSurfaceGetWidth(s) == 576 && IOSurfaceGetHeight(s) == 576 &&
              IOSurfaceGetBytesPerRow(s) == sp.row && IOSurfaceGetAllocSize(s) == sp.bytes);
        // Direct sub-dimension views (multiple-of-4 height): 576, 512, 204, 180.
        for (size_t dim : {576u, 512u, 204u, 180u}) {
            CHECK(!IOSurfaceLock(s, 0, nullptr));
            std::memset(IOSurfaceGetBaseAddress(s), 0xee, sp.bytes);
            CHECK(!IOSurfaceUnlock(s, 0, nullptr));
            Log log;
            auto dev = open(log, s, "async");
            auto q = [dev newCommandQueue];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sp.fmt
                                                                             width:dim height:dim mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = usage;
                auto t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
                CHECK(t && t.width == dim && t.height == dim && t.pixelFormat == sp.fmt &&
                      t.usage == usage && t.bytesPerRow == sp.row && t.iosurface == s);
                CHECK(log.imports == 1 && IOSurfaceGetUseCount(s) == 1);
                // CPU upload/readback within sub-rect leaves outside backing bytes intact.
                std::vector<uint8_t> src(dim * dim * sp.pixel, 0x37);
                std::vector<uint8_t> dst(dim * dim * sp.pixel, 0x00);
                [t replaceRegion:MTLRegionMake2D(0, 0, dim, dim) mipmapLevel:0
                       withBytes:src.data() bytesPerRow:dim * sp.pixel];
                [t getBytes:dst.data() bytesPerRow:dim * sp.pixel
                 fromRegion:MTLRegionMake2D(0, 0, dim, dim) mipmapLevel:0];
                CHECK(src == dst);
                // Real render pass submission on the sub-dimension IOSurface view.
                auto cmd = [q commandBuffer];
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = t;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            }
            CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s) && log.frees == 1);
            if (dim < 576) {
                CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, nullptr));
                const auto *base = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(s));
                CHECK(base[dim * sp.pixel] == 0xee && base[dim * sp.row] == 0xee);
                CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, nullptr));
            }
        }
        // Odd height sub-dimension (203x203) falls back cleanly to staged path.
        {
            CHECK(!IOSurfaceLock(s, 0, nullptr));
            std::memset(IOSurfaceGetBaseAddress(s), 0xdd, sp.bytes);
            CHECK(!IOSurfaceUnlock(s, 0, nullptr));
            auto ch = std::make_unique<TimelineChannel>();
            auto *trace = ch.get();
            trace->host.params.max_bo_bytes = 32u << 20;
            trace->host.device.va_size = 48u << 20;
            trace->allow(4);
            trace->inspect = [](auto &h, const auto &ib) { CHECK(ib.bytes && h.translate(ib.iova, ib.bytes, 1)); };
            std::shared_ptr<Session> session;
            CHECK(!Session::open(std::move(ch), session));
            auto dev = [[xMetalDevice alloc] initWithSession:session];
            auto q = [dev newCommandQueue];
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sp.fmt
                                                                             width:203 height:203 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = usage;
                auto t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
                CHECK(t && t.width == 203 && t.height == 203 && t.bytesPerRow == sp.row && t.iosurface == s);
                CHECK(IOSurfaceGetUseCount(s) == 1);
                std::vector<uint8_t> src(203 * 203 * sp.pixel, 0x51);
                std::vector<uint8_t> dst(203 * 203 * sp.pixel, 0x00);
                [t replaceRegion:MTLRegionMake2D(0, 0, 203, 203) mipmapLevel:0
                       withBytes:src.data() bytesPerRow:203 * sp.pixel];
                [t getBytes:dst.data() bytesPerRow:203 * sp.pixel
                 fromRegion:MTLRegionMake2D(0, 0, 203, 203) mipmapLevel:0];
                CHECK(src == dst);
                auto cmd = [q commandBuffer];
                auto rp = [xMetalRenderPassDescriptor new];
                rp.colorTexture = t;
                rp.loadAction = MTLLoadActionClear;
                rp.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                CHECK(enc);
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                CHECK(trace->snapshot().submissions == 1);
            }
            // Oversized dimensions must still be rejected.
            for (std::pair<size_t,size_t> bad : {std::pair<size_t,size_t>{577, 576}, {576, 577}}) {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sp.fmt
                                                                             width:bad.first height:bad.second mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = usage;
                CHECK(![dev newTextureWithDescriptor:td iosurface:s plane:0]);
            }
            CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
            CHECK(!IOSurfaceLock(s, kIOSurfaceLockReadOnly, nullptr));
            const auto *base = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(s));
            CHECK(base[203 * sp.pixel] == 0xdd && base[203 * sp.row] == 0xdd);
            CHECK(!IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, nullptr));
        }
        CFRelease(s);
    }
    std::puts("PASS pooled 576x576 BGRA8/RGBA16F usage=7 sub-dimension views (576/512/204/180 direct, 203 staged, >576 rejected)");
}

// Non-drawable l10r views from a default-cache, non-page-sized IOSurface.
// Reuse the 32-bit color test to exercise STORE, read alias, seed and padding.
void stagedTenBit(NSString *dir)
{
    constexpr size_t w=105,h=105,row=448,span=row*h;
    constexpr uint32_t format=0x6c313072;
    auto s=makeImage(w,h,row,span,0,format);
    CHECK(s && IOSurfaceGetAllocSize(s)==47040);
    Log log;
    auto dev=open(log,s,"staged-server");
    @autoreleasepool {
        auto d=targetDescriptor(w,h);
        d.pixelFormat=MTLPixelFormatBGR10A2Unorm;
        d.usage=MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:1]);
        CHECK(![dev newBufferWithIOSurface:s]);
        for (auto bad:{makeImage(w,h,row,span,0,format,false,false,1),
                       makeImage(w,h,row,span,0,format,true),
                       makeImage(w,h,row,span,0,format,false,true),
                       makeImage(w,h,row,span+64,0,format),
                       makeImage(w,h,w*4,w*h*4,0,format)}) {
            CHECK(bad && ![dev newTextureWithDescriptor:d iosurface:bad plane:0] && !IOSurfaceGetUseCount(bad));
            CFRelease(bad);
        }
        for (unsigned i=0;i<7;++i) {
            MTLTextureDescriptor *bad=[d copy];
            if (i==0) bad.pixelFormat=MTLPixelFormatBGRA8Unorm;
            if (i==1) bad.usage=MTLTextureUsageUnknown;
            if (i==2) bad.usage=MTLTextureUsageRenderTarget;
            if (i==3) bad.hazardTrackingMode=MTLHazardTrackingModeUntracked;
            if (i==4) bad.cpuCacheMode=MTLCPUCacheModeWriteCombined;
            if (i==5) [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES];
            if (i==6) [(id<SurfaceDisplayFramebuffer>)bad setFramebufferOnly:YES];
            CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
        }
        CHECK(!log.imports && !IOSurfaceGetUseCount(s));
    }
    CHECK(!dev.session->close());
    for (auto mode:{"staged","staged-server","staged-async"})
        stagedBGRA(dir,mode,w,h,row,row,false,false,SurfaceElements::Declared,s);
    stagedBGRA(dir,"staged-server",w,h,row,row,true,false,SurfaceElements::Declared,s);
    CFRelease(s);
}

// A wrapped 204-pixel export may have its own purgeable VM object.
// Exercise both status fields independently of the host IOSurface service.
void exportVMStates()
{
    ExportVMState vm;
    CHECK(!vm.permitsTransfer());
    for (kern_return_t result : {KERN_SUCCESS, KERN_INVALID_ARGUMENT, KERN_FAILURE,
                                  KERN_INVALID_ADDRESS, KERN_PROTECTION_FAILURE}) {
        for (int state : {-1, VM_PURGABLE_NONVOLATILE, VM_PURGABLE_VOLATILE,
                          VM_PURGABLE_EMPTY, VM_PURGABLE_DENY, 0x100}) {
            const bool accepted = result == KERN_INVALID_ARGUMENT ||
                                  (result == KERN_SUCCESS && state == VM_PURGABLE_NONVOLATILE);
            const ExportVMState sample{result,state};
            CHECK(sample.permitsTransfer() == accepted);
        }
    }
    for (size_t pixel : {4u,8u}) {
        const size_t page = getpagesize();
        const size_t bytes = 204 * 204 * pixel;
        memory_object_size_t length = (bytes + page - 1) & ~(page - 1);
        const vm_prot_t prot = VM_PROT_READ | VM_PROT_WRITE;
        mach_port_t memory = MACH_PORT_NULL;
        vm_address_t address = 0;
        CHECK(!mach_make_memory_entry_64(mach_task_self(),&length,0,
                prot | MAP_MEM_NAMED_CREATE | MAP_MEM_PURGABLE,&memory,MACH_PORT_NULL));
        CHECK(!vm_map(mach_task_self(),&address,length,0,VM_FLAGS_ANYWHERE,memory,0,false,
                      prot,prot,VM_INHERIT_NONE));
        CHECK(!mach_port_deallocate(mach_task_self(),memory));
        std::memset(reinterpret_cast<void *>(address),0x6b,bytes);
        CHECK(vm.check(address) && vm.result == KERN_SUCCESS && vm.state == VM_PURGABLE_NONVOLATILE);
        for (int requested : {VM_PURGABLE_VOLATILE, VM_PURGABLE_EMPTY, VM_PURGABLE_NONVOLATILE}) {
            int previous = requested;
            CHECK(!vm_purgable_control(mach_task_self(),address,VM_PURGABLE_SET_STATE,&previous));
            CHECK(vm.check(address) == (requested == VM_PURGABLE_NONVOLATILE));
            CHECK(vm.result == KERN_SUCCESS &&
                  (vm.state == requested || (requested == VM_PURGABLE_VOLATILE && vm.state == VM_PURGABLE_EMPTY)));
        }
        CHECK(!vm_deallocate(mach_task_self(),address,length));
    }
    std::puts("PASS staged export VM status and state, real volatile and discarded BGRA/RGhA backing");
}

void wrappedExports(NSString *dir)
{
    constexpr size_t n=204;
    const size_t page=getpagesize();
    for (bool half:{false,true}) @autoreleasepool {
        const size_t pixel=half?8:4, row=n*pixel, bytes=n*row;
        const uint32_t format=half?0x52476841:0x42475241;
        const size_t extent=(bytes+page-1)&~(page-1);
        auto storage=static_cast<uint8_t *>(mmap(nullptr,extent+2*page,PROT_NONE,MAP_PRIVATE|MAP_ANON,-1,0));
        CHECK(storage!=MAP_FAILED);
        auto pixels=storage+page;
        CHECK(!mprotect(pixels,extent,PROT_READ|PROT_WRITE));
        std::memset(pixels,0x6b,extent);
        auto create=[&](size_t width,size_t pitch,size_t size,uint8_t *address) {
            return IOSurfaceCreate((__bridge CFDictionaryRef)@{
                (__bridge NSString *)kIOSurfaceWidth:@(width), (__bridge NSString *)kIOSurfaceHeight:@(n),
                (__bridge NSString *)kIOSurfaceBytesPerElement:@(pixel),
                (__bridge NSString *)kIOSurfaceBytesPerRow:@(pitch),
                (__bridge NSString *)kIOSurfacePixelFormat:@(format),
                (__bridge NSString *)kIOSurfaceAllocSize:@(size),
                @"IOSurfaceAddress":@(uintptr_t(address))
            });
        };
        auto s=create(n,row,bytes,pixels);
        CHECK(s && IOSurfaceGetBaseAddress(s)==pixels && IOSurfaceGetAllocSize(s)==bytes);
        uint32_t state=kIOSurfacePurgeableKeepCurrent;
        CHECK(IOSurfaceSetPurgeable(s,kIOSurfacePurgeableKeepCurrent,&state)==KERN_INVALID_ARGUMENT);
        if (half)
            stagedHalfFloat(dir,"staged-async",n,row,1664,n,kIOSurfaceMapDefaultCache,0,SurfaceElements::Declared,s);
        else for (bool tamper:{false,true})
            stagedBGRA(dir,"staged-server",n,n,row,832,tamper,false,SurfaceElements::Declared,s);
        CHECK(std::all_of(pixels+bytes,pixels+extent,[](uint8_t x){return x==0x6b;}));

        Log log;
        auto dev=open(log,s,"staged-server");
        @autoreleasepool {
            auto d=targetDescriptor(n,n);
            d.pixelFormat=half?MTLPixelFormatRGBA16Float:MTLPixelFormatBGRA8Unorm;
            auto rejected=[&](IOSurfaceRef bad) {
                CHECK(bad && ![dev newTextureWithDescriptor:d iosurface:bad plane:0] &&
                      !IOSurfaceGetUseCount(bad) && !dev.currentAllocatedSize);
            };
            CHECK(![dev newBufferWithIOSurface:s]);
            rejected(s);
            d.usage=MTLTextureUsageShaderRead;
            rejected(s);
            d.usage|=MTLTextureUsageRenderTarget;
            d.hazardTrackingMode=MTLHazardTrackingModeUntracked;
            rejected(s);
            d.hazardTrackingMode=MTLHazardTrackingModeDefault;
            for (uint32_t requested:{kIOSurfacePurgeableVolatile,kIOSurfacePurgeableEmpty}) {
                auto ordinary=makeImage(n,n,row,bytes,0,format,false,false,pixel);
                CHECK(ordinary && !IOSurfaceSetPurgeable(ordinary,requested,nullptr));
                rejected(ordinary);
                CFRelease(ordinary);
            }
            auto padded=create(n-1,row,bytes,pixels);
            d.width=n-1;
            rejected(padded);
            CFRelease(padded);
            d.width=n;
            CHECK(!mprotect(pixels,extent,PROT_READ));
            rejected(s);
            CHECK(!mprotect(pixels,extent,PROT_READ|PROT_WRITE));
            auto image=[dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(image && IOSurfaceGetUseCount(s)==1);
            // A second address for the same VM bytes must not bypass
            // ownership while the first texture is still live.
            vm_address_t alias=0;
            vm_prot_t current=0,maximum=0;
            CHECK(!vm_remap(mach_task_self(),&alias,extent,0,VM_FLAGS_ANYWHERE,mach_task_self(),
                            vm_address_t(pixels),false,&current,&maximum,VM_INHERIT_NONE));
            auto peer=create(n,row,bytes,reinterpret_cast<uint8_t *>(alias));
            CHECK(peer && IOSurfaceGetBaseAddress(peer)!=pixels &&
                  ![dev newTextureWithDescriptor:d iosurface:peer plane:0] && !IOSurfaceGetUseCount(peer));
            CFRelease(peer);
            CHECK(!vm_deallocate(mach_task_self(),alias,extent));
            CHECK(!mprotect(pixels+extent-page,page,PROT_NONE));
            uint64_t data=0x1234;
            const auto last=MTLRegionMake2D(n-1,n-1,1,1);
            mustReject([&]{ [image getBytes:&data bytesPerRow:pixel fromRegion:last mipmapLevel:0]; },NSInternalInconsistencyException);
            mustReject([&]{ [image replaceRegion:last mipmapLevel:0 withBytes:&data bytesPerRow:pixel]; },NSInternalInconsistencyException);
            CHECK(data==0x1234 && !mprotect(pixels+extent-page,page,PROT_READ|PROT_WRITE));
        }
        CHECK(!dev.session->close() && !log.imports && !IOSurfaceGetUseCount(s));
        CFRelease(s);
        CHECK(!munmap(storage,extent+2*page));
    }
    std::puts("PASS externally backed BGRA/RGhA export, VM permissions, guard rows, seed and staging");
}

void packedExports(NSString *dir)
{
    // Test both implicit byte elements and explicitly described plane 0.
    // The shared routines exercise upload, readback, the last texel, row
    // padding, writeback, aliasing, cross-device exclusion and lifetime.
    for (auto elements : {SurfaceElements::DefaultByte,SurfaceElements::SinglePlane}) {
        stagedBGRA(dir,"staged-server",204,204,816,832,false,false,elements);
        stagedHalfFloat(dir,"staged-async",204,1632,1664,204,kIOSurfaceMapDefaultCache,0,elements);
    }
    // The layout qualifies for a direct import by size, but a missing
    // element declaration still requires staging on a coherent device.
    stagedBGRA(dir,"staged",64,64,256,256,false,false,SurfaceElements::DefaultByte);
    stagedBGRA(dir,"staged-server",204,204,816,832,true,false,SurfaceElements::DefaultByte);

    constexpr uint32_t tag=0x42475241;
    constexpr size_t n=204, row=816;
    auto s=makeImage(n,n,row,row*n,0,tag,false,false,4,kIOSurfaceMapDefaultCache,true);
    CHECK(s && IOSurfaceGetBytesPerElement(s)==1);
    Log log;
    auto dev=open(log,s);
    @autoreleasepool {
        auto d=targetDescriptor(n,n);
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        d.usage|=MTLTextureUsageShaderRead;
        for (auto bad:{makeImage(n,n,row,row*n,0,tag,false,false,2),
                       makeImage(n,n,832,832*n,0,tag,false,false,1),
                       makeImage(n,n,row,(row*n+4095)&~size_t(4095),0,tag,false,false,1),
                       makeImage(n,n,row,row*n,0,tag,true,false,1),
                       makeImage(n,n,row,row*n,0,0x52474241,false,false,1),
                       makeImage(n,n,row,row*n,0,tag,false,true,1)}) {
            CHECK(bad && ![dev newTextureWithDescriptor:d iosurface:bad plane:0] && !IOSurfaceGetUseCount(bad));
            CFRelease(bad);
        }
        d.hazardTrackingMode=MTLHazardTrackingModeUntracked;
        CHECK(![dev newTextureWithDescriptor:d iosurface:s plane:0]);
        CHECK(!log.imports && !IOSurfaceGetUseCount(s) && !dev.currentAllocatedSize);
    }
    CHECK(!dev.session->close());
    CFRelease(s);
    std::puts("PASS packed export metadata, padded GPU staging, no direct imports and mismatched views rejected");
}

void displaySampling(NSString *dir, bool half)
{
    using namespace xmetal::a8xx;
    constexpr unsigned width=128, height=74;
    const unsigned row=width*(half?8u:4u);
    auto s=makeImage(width,height,row,row*height,0,half?0x52476841:0x42475241,false,false,half?8:4);
    auto channel=std::make_unique<TimelineChannel>();
    auto *ch=channel.get();
    ch->host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
    ch->host.device.va_size=64u<<20;
    std::shared_ptr<Session> session;
    CHECK(s && !Session::open(std::move(channel), session));
    auto dev=[[xMetalDevice alloc] initWithSession:session];
    ch->allow(32);
    @autoreleasepool {
        auto d=targetDescriptor(width,height);
        if (half) d.pixelFormat=MTLPixelFormatRGBA16Float;
        auto separate=[dev newTextureWithDescriptor:d];
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
        d.usage|=MTLTextureUsageShaderRead;
        auto image=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(image && image.isFramebufferOnly && image.usage==d.usage && separate);
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:NO];
        d.usage=MTLTextureUsageShaderRead;
        auto alias=[dev newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(alias && alias.backing==image.backing && !alias.isFramebufferOnly);
        auto queue=[dev newCommandQueue];
        NSError *err=nil;
        auto lib=[dev newLibraryWithFile:[dir stringByAppendingPathComponent:@"fragment.metallib"] error:&err];
        auto rp=[MTLRenderPipelineDescriptor new];
        rp.colorAttachments[0].pixelFormat=d.pixelFormat;
        auto pso=[dev newRenderPipelineStateWithDescriptor:rp vertexFunction:[lib newFunctionWithName:@"canvas"]
                                         fragmentFunction:[lib newFunctionWithName:@"texelAtPixel"] error:&err];
        CHECK(lib && pso && !err);
        for (unsigned mode=0;mode<6;++mode) @autoreleasepool {
            const bool feedback=mode>=2, clear=mode==4;
            auto dst=feedback ? image : separate;
            const auto gpu=image.backing->gpuAddress(), target=dst.backing->gpuAddress();
            unsigned copies=0, draws=0, clears=0;
            ImageView snapshot{};
            ch->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                CHECK(IOSurfaceGetUseCount(s)==1);
                if (clear && !clears) {
                    constexpr auto prefix=sm8850gpu::context::commonWords;
                    a8xx_test::PassTrace pass;
                    CHECK(ib.bytes>prefix*4 && pass.decode(p+prefix,ib.bytes/4-prefix));
                    CHECK(pass.clears && pass.stores && pass.transfers.back().base==gpu);
                    ++clears;
                    return;
                }
                uint64_t src=0, copied=0, flags=0, sampled=0, rt=0;
                CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,uint32_t key,const uint32_t *v,uint32_t n) {
                    if (reg && key==0xb2c0 && n==5) src=ib2_test::address(v+2);
                    if (reg && key==0x8c17 && n==4) copied=ib2_test::address(v+1);
                    if (reg && key==0x8c20 && n==3) flags=ib2_test::address(v);
                    if (reg && key==0x8822 && n==6) rt=ib2_test::address(v+3);
                    if (reg && key==0x8820 && n==8) rt=ib2_test::address(v+5);
                    if (reg && key==0xa9e4 && n==2) sampled=ib2_test::address(v);
                    return true;
                }));
                if (copied) {
                    CHECK(feedback && src==gpu && copied!=gpu && copies==draws && clears==unsigned(clear));
                    ImageSpec spec{colorImageFormat(d.pixelFormat),Placement::PreferCompressed,width,height,Color|Sampled};
                    for (auto &[handle,bo]:host.bos) if (copied>=bo.va && copied-bo.va<bo.bytes) {
                        CHECK(!bo.leased && !bo.mapped && bo.permissions==3);
                        CHECK(bindImage(spec,bo.va,bo.bytes,snapshot));
                    }
                    CHECK(snapshot.pixels==copied && snapshot.metadata==flags);
                    ++copies;
                } else {
                    CHECK(sampled && rt==target && copies==(feedback ? draws+1 : 0));
                    auto *table=reinterpret_cast<const uint32_t *>(host.translate(sampled,64,1));
                    if (feedback) CHECK(!std::memcmp(table,snapshot.sampled.data(),64));
                    else CHECK((ib2_test::address(table)&((1ull<<39)-1))==gpu);
                    ++draws;
                }
            };
            auto cmd=mode&1 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            @autoreleasepool {
                auto pass=[xMetalRenderPassDescriptor new];
                pass.colorTexture=dst;
                pass.loadAction=clear ? MTLLoadActionClear : MTLLoadActionLoad;
                pass.storeAction=MTLStoreActionStore;
                auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
                uint32_t mip=0;
                [enc setRenderPipelineState:pso];
                [enc setFragmentTexture:mode&1 ? alias : image atIndex:0];
                [enc setFragmentBytes:&mip length:4 atIndex:0];
                for (unsigned i=0;i<(mode==5?2u:1u);++i)
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
            }
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr,"display %u mode=%u %s %s\n",row,mode,cmd.failureStage,cmd.error.description.UTF8String);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
            CHECK(draws==(mode==5?2u:1u) && copies==(feedback?draws:0) && clears==unsigned(clear));
            ch->inspect=nullptr;
        }
        // Ordinary write-only drawables and framebufferOnly drawables must still forbid sampling.
        for (bool withRead : {false, true}) @autoreleasepool {
            const unsigned dh = 64;
            auto ds = makeImage(width,dh,row,row*dh,0,half?0x52476841:0x42475241,false,true,half?8:4);
            CHECK(ds);
            Log dlog;
            auto ddev = open(dlog, ds, "wc-ok");
            @autoreleasepool {
                auto dd = targetDescriptor(width,dh);
                if (half) dd.pixelFormat = MTLPixelFormatRGBA16Float;
                auto dsep = [ddev newTextureWithDescriptor:dd];
                [(id<SurfaceDisplayFramebuffer>)dd setIsDrawable:YES];
                [(id<SurfaceDisplayFramebuffer>)dd setFramebufferOnly:YES];
                dd.usage = withRead ? (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead) : MTLTextureUsageRenderTarget;
                auto drawable = [ddev newTextureWithDescriptor:dd iosurface:ds plane:0];
                CHECK(drawable && drawable.isFramebufferOnly && !drawable.displayShaderRead && dsep);
                auto dq = [ddev newCommandQueue];
                NSError *derr = nil;
                auto dlib = [ddev newLibraryWithFile:[dir stringByAppendingPathComponent:@"fragment.metallib"] error:&derr];
                auto drp = [MTLRenderPipelineDescriptor new];
                drp.colorAttachments[0].pixelFormat = dd.pixelFormat;
                auto dpso = [ddev newRenderPipelineStateWithDescriptor:drp vertexFunction:[dlib newFunctionWithName:@"canvas"]
                                                      fragmentFunction:[dlib newFunctionWithName:@"texelAtPixel"] error:&derr];
                CHECK(dlib && dpso && !derr);
                auto cmd = [dq commandBuffer];
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = dsep;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                uint32_t mip = 0;
                [enc setRenderPipelineState:dpso];
                [enc setFragmentTexture:drawable atIndex:0];
                [enc setFragmentBytes:&mip length:4 atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence &&
                      !dlog.events.submissions);
            }
            CHECK(!ddev.session->close() && !IOSurfaceGetUseCount(ds));
            CFRelease(ds);
        }
    }
    CHECK(!IOSurfaceGetUseCount(s) && !dev.session->close());
    CFRelease(s);
    std::printf("PASS %s framebufferOnly usage=5, direct and alias, clear/load, 5 A2D snapshots and 7 draws\n",half?"RGhA":"BGRA");
}

void feedbackSnapshots(NSString *dir)
{
    NSString *checksPath = [dir stringByAppendingPathComponent:@"render-checks.metallib"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:checksPath]) return;
    auto channel = std::make_unique<TimelineChannel>();
    auto *ch = channel.get();
    ch->host.device.va_size = 96u << 20;
    ch->host.params.max_bo_bytes = 16u << 20;
    ch->allow(512);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel), session));
    auto dev = [[xMetalDevice alloc] initWithSession:session];
    @autoreleasepool {
    auto queue = [dev newCommandQueue];
    NSError *err = nil;
    auto lib = [dev newLibraryWithFile:checksPath error:&err];
    CHECK(lib && !err && queue);
    auto vsFull = [lib newFunctionWithName:@"airFullscreen"];
    auto fsGlass = [lib newFunctionWithName:@"airGlass"];
    auto fsFour = [lib newFunctionWithName:@"airFour"];
    auto fsQuad = [lib newFunctionWithName:@"airQuadDepth"];
    CHECK(vsFull && fsGlass && fsFour && fsQuad);
    auto makePSO = [&](MTLPixelFormat color, xMetalFunction *fs,
                       MTLPixelFormat stencil = MTLPixelFormatInvalid) -> xMetalRenderPipelineState * {
        auto rp = [MTLRenderPipelineDescriptor new];
        rp.colorAttachments[0].pixelFormat = color;
        rp.stencilAttachmentPixelFormat = stencil;
        NSError *e = nil;
        auto pso = [dev newRenderPipelineStateWithDescriptor:rp vertexFunction:vsFull fragmentFunction:fs error:&e];
        if (e) std::fprintf(stderr, "feedback PSO err format=%lu: %s\n", (unsigned long)color, e.description.UTF8String);
        CHECK(pso && !e);
        return pso;
    };
    auto sampler = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    CHECK(sampler);
    constexpr float scale = 1.0f;
    constexpr auto prefix = sm8850gpu::context::commonWords;

    struct IBStats {
        unsigned a2dIBs = 0, a2dBlits = 0, gmemDraws = 0, gmemPassCount = 0;
        unsigned gmemClears = 0, gmemCopyImages = 0, linearBlits = 0;
        std::vector<std::pair<uint32_t, uint32_t>> blitSizes;
        std::vector<a8xx_test::PassTrace> passes;
        std::vector<std::array<uint32_t, 64>> fourTables;
    };
    auto attachInspectorOn = [&](TimelineChannel *target, IBStats &stats, bool captureFour = false) {
        target->inspect = [&stats, captureFour](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(ib.bytes % 4 == 0);
            const auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            const size_t words = ib.bytes / 4;
            unsigned blits = 0, memcpys = 0;
            uint32_t dstW = 0, dstH = 0;
            CHECK(ib2_test::walk(p, words, [&](size_t, bool reg, uint32_t key, const uint32_t *v, uint32_t n) {
                if (reg && key == 0x8505 && n == 2) {
                    dstW = (v[1] & 0xffffu) + 1u;
                    dstH = (v[1] >> 16) + 1u;
                } else if (!reg && key == 0x2c) {
                    ++blits;
                    stats.blitSizes.emplace_back(dstW, dstH);
                } else if (!reg && key == 0x75) {
                    ++memcpys;
                }
                return true;
            }));
            if (blits) {
                ++stats.a2dIBs;
                stats.a2dBlits += blits;
                return;
            }
            if (memcpys) {
                ++stats.linearBlits;
                return;
            }
            auto scanDraws = [&](const uint32_t *body, size_t count) {
                uint64_t tableAddr = 0;
                CHECK(ib2_test::walk(body, count, [&](size_t, bool r, uint32_t k, const uint32_t *v, uint32_t n) {
                    if (r && k == 0xa9e4 && n == 2) tableAddr = ib2_test::address(v);
                    if (!r && k == 0x38) {
                        ++stats.gmemDraws;
                        if (captureFour && tableAddr) {
                            std::array<uint32_t, 64> raw{};
                            std::memcpy(raw.data(), host.translate(tableAddr, 256, 1), 256);
                            stats.fourTables.push_back(raw);
                        }
                    }
                    return true;
                }));
            };
            a8xx_test::PassTrace pass{};
            if (words > prefix && pass.decode(p + prefix, words - prefix)) {
                stats.passes.push_back(pass);
                if (!pass.jumps) {
                    if (pass.clears && !pass.loads) ++stats.gmemClears;
                    else if (pass.loads && pass.stores) ++stats.gmemCopyImages;
                    return;
                }
                ++stats.gmemPassCount;
                const auto *child = reinterpret_cast<const uint32_t *>(host.translate(pass.child, pass.childWords * 4, 1));
                scanDraws(child, pass.childWords);
                return;
            }
            // GMEM pass with framebuffer-fetch CCU barriers or Sysmem draw IB.
            a8xx_test::PassTrace gmem{};
            uint32_t op = ~0u;
            uint64_t blitBase = 0;
            uint64_t childAddr = 0;
            uint32_t childWords = 0;
            CHECK(ib2_test::walk(p, words, [&](size_t, bool r, uint32_t k, const uint32_t *v, uint32_t n) {
                if (r) {
                    for (uint32_t i = 0; i < n; ++i) {
                        const uint32_t reg = k + i;
                        if (reg == 0x88e3) op = v[i];
                        else if (reg == 0x88d8) blitBase = v[i];
                        else if (reg == 0x88d9) blitBase |= uint64_t(v[i]) << 32;
                    }
                } else if (k == 0x65 && n == 1 && v[0] == 0x84) {
                    ++gmem.starts;
                } else if (k == 0x46 && n == 1 && (v[0] & 0xffu) == 0x1e && op != ~0u) {
                    const uint32_t kind = op & 3u;
                    if (kind == 0) ++gmem.stores;
                    else if (kind == 2) ++gmem.clears;
                    else if (kind == 3) ++gmem.loads;
                    gmem.transfers.push_back({op, 0, 0, blitBase});
                    op = ~0u;
                } else if (k == 0x3f && n == 3) {
                    childAddr = ib2_test::address(v);
                    childWords = v[2];
                    ++gmem.jumps;
                }
                return true;
            }));
            if (gmem.starts && childAddr && childWords) {
                gmem.child = childAddr;
                gmem.childWords = childWords;
                stats.passes.push_back(gmem);
                ++stats.gmemPassCount;
                const auto *child = reinterpret_cast<const uint32_t *>(host.translate(childAddr, childWords * 4, 1));
                scanDraws(child, childWords);
                return;
            }
            if (childAddr && childWords) {
                const auto *child = reinterpret_cast<const uint32_t *>(host.translate(childAddr, childWords * 4, 1));
                scanDraws(child, childWords);
            } else {
                scanDraws(p, words);
            }
        };
    };
    auto attachInspector = [&](IBStats &stats, bool captureFour = false) {
        attachInspectorOn(ch, stats, captureFour);
    };

    auto psoBGRA = makePSO(MTLPixelFormatBGRA8Unorm, fsGlass);
    auto psoBGRAsRGB = makePSO(MTLPixelFormatBGRA8Unorm_sRGB, fsGlass);
    auto psoFour = makePSO(MTLPixelFormatBGRA8Unorm, fsFour);
    auto psoStencilDraw = makePSO(MTLPixelFormatBGRA8Unorm, fsQuad, MTLPixelFormatStencil8);
    auto psoStencilSample = makePSO(MTLPixelFormatBGRA8Unorm, fsGlass, MTLPixelFormatStencil8);
    auto psoBGR10 = makePSO(MTLPixelFormatBGR10A2Unorm, fsGlass);
    auto psoRG16F = makePSO(MTLPixelFormatRG16Float, fsGlass);
    auto psoR8 = makePSO(MTLPixelFormatR8Unorm, fsGlass);

    // T1: Private mipRoot 4-level pyramid disjoint downsample (DontCare + 2 draws -> 1 copy) & upsample.
    @autoreleasepool {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:128 height:64 mipmapped:YES];
        td.mipmapLevelCount = 4;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto pyramid = [dev newTextureWithDescriptor:td];
        CHECK(pyramid && pyramid.mipRoot == pyramid && pyramid.mipmapLevelCount == 4);
        auto mip0 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                    levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
        auto mip2 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                    levels:NSMakeRange(2, 1) slices:NSMakeRange(0, 1)];
        CHECK(mip0 && mip2 && mip0.width == 128 && mip0.height == 64 && mip2.width == 32 && mip2.height == 16);
        {
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = mip2;
            pass.loadAction = MTLLoadActionDontCare;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoBGRA];
            [enc setFragmentTexture:mip0 atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.blitSizes.size() == 1 &&
                  st.blitSizes[0].first == 128 && st.blitSizes[0].second == 64);
            CHECK(st.gmemPassCount == 1 && st.gmemDraws == 2 && !st.gmemClears);
        }
        {
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = mip0;
            pass.loadAction = MTLLoadActionClear;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoBGRA];
            [enc setFragmentTexture:mip2 atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.blitSizes.size() == 1 &&
                  st.blitSizes[0].first == 32 && st.blitSizes[0].second == 16);
            CHECK(st.gmemPassCount == 1 && st.gmemDraws == 1 && !st.gmemClears);
        }
        ch->inspect = nullptr;
    }

    // T2: Write mipRoot level L=1 while sampling full 4-level chain + 2nd draw incremental 1-level refresh + unretained.
    for (bool unretained : {false, true}) @autoreleasepool {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:128 height:64 mipmapped:YES];
        td.mipmapLevelCount = 4;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto pyramid = [dev newTextureWithDescriptor:td];
        auto mip1 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                    levels:NSMakeRange(1, 1) slices:NSMakeRange(0, 1)];
        CHECK(pyramid && mip1 && mip1.width == 64 && mip1.height == 32);
        IBStats st{};
        attachInspector(st);
        auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        @autoreleasepool {
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = mip1;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoBGRA];
            [enc setFragmentTexture:pyramid atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
        // First draw copies all 4 levels in 1 A2D IB; second draw refreshes only level 1 (64x32) in 1 A2D IB.
        CHECK(st.a2dIBs == 2 && st.a2dBlits == 5 && st.blitSizes.size() == 5);
        CHECK(st.blitSizes[0].first == 128 && st.blitSizes[0].second == 64);
        CHECK(st.blitSizes[1].first == 64 && st.blitSizes[1].second == 32);
        CHECK(st.blitSizes[2].first == 32 && st.blitSizes[2].second == 16);
        CHECK(st.blitSizes[3].first == 16 && st.blitSizes[3].second == 8);
        CHECK(st.blitSizes[4].first == 64 && st.blitSizes[4].second == 32);
        CHECK(st.gmemPassCount == 2 && st.gmemDraws == 2);
        ch->inspect = nullptr;
    }

    // T3: Same-format view & sRGB <-> linear paired views (Shared + Private) + IOSurface with PixelFormatView.
    for (bool priv : {false, true}) @autoreleasepool {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:128 height:64 mipmapped:NO];
        td.storageMode = priv ? MTLStorageModePrivate : MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto lin = [dev newTextureWithDescriptor:td];
        CHECK(lin);
        auto sameView = [lin newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm];
        auto srgbView = [lin newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
        CHECK(sameView && srgbView && sameView.backing == lin.backing && srgbView.backing == lin.backing);
        struct Pair { xMetalTexture *rt; xMetalTexture *src; xMetalRenderPipelineState *pso; };
        const Pair pairs[] = {{lin, sameView, psoBGRA}, {lin, srgbView, psoBGRA}, {srgbView, lin, psoBGRAsRGB}};
        for (const auto &c : pairs) @autoreleasepool {
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = c.rt;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:c.pso];
            [enc setFragmentTexture:c.src atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemDraws == 1);
        }
        ch->inspect = nullptr;
    }
    @autoreleasepool {
        auto surf = makeImage(128, 64, 512, 512 * 64);
        CHECK(surf);
        struct DirectImportChannel final : Channel {
            TimelineChannel inner;
            IOSurfaceRef surface;
            uint64_t gpu = 0;
            bool active = false;
            explicit DirectImportChannel(IOSurfaceRef s) : surface(s)
            {
                inner.host.device.va_size = 64u << 20;
                inner.host.params.max_bo_bytes = 16u << 20;
                inner.host.params.flags |= NativeAdrenoParamsImportRwCoherent;
                inner.allow(16);
            }
            bool concurrentWait() const override { return inner.concurrentWait(); }
            IOReturn map(uint32_t t, void **a, uint64_t *n) override { return inner.map(t, a, n); }
            IOReturn unmap(uint32_t t, void *a) override { return inner.unmap(t, a); }
            IOReturn close() override { return inner.close(); }
            IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
            {
                if (method == NativeAdrenoMethodBoImport) {
                    NativeAdrenoAbiBoImport req{};
                    CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoAllocReply));
                    std::memcpy(&req, in, n);
                    CHECK(!active && req.bytes == IOSurfaceGetAllocSize(surface) &&
                          req.address == uintptr_t(IOSurfaceGetBaseAddress(surface)));
                    active = true;
                    const NativeAdrenoAbiBoAllocReply reply{imported};
                    std::memcpy(out, &reply, m);
                    return kIOReturnSuccess;
                }
                if (method == NativeAdrenoMethodBoMap) {
                    NativeAdrenoAbiBoMap req{};
                    CHECK(in && n == sizeof(req) && out && m == sizeof(NativeAdrenoAbiBoMapReply));
                    std::memcpy(&req, in, n);
                    if (req.handle == imported) {
                        CHECK(active && !gpu && req.permissions == 3);
                        gpu = req.iova;
                        const NativeAdrenoAbiBoMapReply reply{gpu};
                        std::memcpy(out, &reply, m);
                        return kIOReturnSuccess;
                    }
                }
                if (method == NativeAdrenoMethodBoFree) {
                    NativeAdrenoAbiBoFree req{};
                    CHECK(in && n == sizeof(req) && !out && !m);
                    std::memcpy(&req, in, n);
                    if (req.handle == imported) {
                        CHECK(active);
                        active = false;
                        gpu = 0;
                        return kIOReturnSuccess;
                    }
                }
                return inner.call(method, in, n, out, m);
            }
        };
        auto ioCh = std::make_unique<DirectImportChannel>(surf);
        auto *ioRaw = ioCh.get();
        std::shared_ptr<Session> ioSession;
        CHECK(!Session::open(std::move(ioCh), ioSession));
        auto ioDev = [[xMetalDevice alloc] initWithSession:ioSession];
        auto ioQueue = [ioDev newCommandQueue];
        NSError *ioErr = nil;
        auto ioLib = [ioDev newLibraryWithFile:checksPath error:&ioErr];
        CHECK(ioLib && !ioErr && ioQueue);
        auto ioRP = [MTLRenderPipelineDescriptor new];
        ioRP.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        auto ioPSO = [ioDev newRenderPipelineStateWithDescriptor:ioRP
                                                  vertexFunction:[ioLib newFunctionWithName:@"airFullscreen"]
                                                fragmentFunction:[ioLib newFunctionWithName:@"airGlass"]
                                                           error:&ioErr];
        CHECK(ioPSO && !ioErr);
        auto td = targetDescriptor(128, 64);
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        auto ioTex = [ioDev newTextureWithDescriptor:td iosurface:surf plane:0];
        CHECK(ioTex && ioTex.displayShaderRead);
        auto ioSRGB = [ioTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
        CHECK(ioSRGB && ioSRGB.backing == ioTex.backing);
        IBStats st{};
        attachInspectorOn(&ioRaw->inner, st);
        @autoreleasepool {
            auto cmd = [ioQueue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = ioTex;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:ioPSO];
            [enc setFragmentTexture:ioSRGB atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
        }
        CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemDraws == 1);
        ioRaw->inner.inspect = nullptr;
        ioSRGB = nil;
        ioTex = nil;
        ioPSO = nil;
        ioLib = nil;
        ioQueue = nil;
        CHECK(!ioDev.session->close() && !IOSurfaceGetUseCount(surf));
        CFRelease(surf);
    }

    // T4: Single draw with two alias slots (T4a: mip 0 + mip 2; T4b: linear + sRGB).
    @autoreleasepool {
        auto plainDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                            width:64 height:64 mipmapped:NO];
        plainDesc.storageMode = MTLStorageModeShared;
        plainDesc.usage = MTLTextureUsageShaderRead;
        auto aux = [dev newTextureWithDescriptor:plainDesc];
        CHECK(aux);
        // T4a: mip 0 + mip 2 on Private mipRoot targeting mip 1.
        {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:128 height:64 mipmapped:YES];
            td.mipmapLevelCount = 4;
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto pyramid = [dev newTextureWithDescriptor:td];
            auto mip0 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                        levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
            auto mip1 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                        levels:NSMakeRange(1, 1) slices:NSMakeRange(0, 1)];
            auto mip2 = [pyramid newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                        levels:NSMakeRange(2, 1) slices:NSMakeRange(0, 1)];
            CHECK(pyramid && mip0 && mip1 && mip2);
            IBStats st{};
            attachInspector(st, true);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = mip1;
            pass.loadAction = MTLLoadActionClear;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoFour];
            [enc setFragmentTexture:mip0 atIndex:8];
            [enc setFragmentTexture:mip2 atIndex:3];
            [enc setFragmentTexture:aux atIndex:20];
            [enc setFragmentTexture:aux atIndex:1];
            [enc setFragmentSamplerState:sampler atIndex:6];
            [enc setFragmentSamplerState:sampler atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 2 && st.a2dBlits == 2 && st.gmemDraws == 1 && st.fourTables.size() == 1);
            const auto &tbl = st.fourTables[0];
            uint64_t addr128 = 0, addr32 = 0;
            const uint64_t rootAddr = pyramid.backing->gpuAddress();
            for (unsigned i = 0; i < 4; ++i) {
                const uint32_t *e = tbl.data() + i * 16;
                const uint64_t addr = e[0] | (uint64_t(e[1] & 0x1ffffu) << 32);
                const uint32_t w = e[2] & 0x7fffu, h = e[2] >> 15;
                CHECK(addr != rootAddr);
                if (w == 128 && h == 64) addr128 = addr;
                if (w == 32 && h == 16) addr32 = addr;
            }
            CHECK(addr128 && addr32 && addr128 != addr32);
        }
        // T4b: linear + sRGB on Shared target in a single draw.
        {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:128 height:64 mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            auto lin = [dev newTextureWithDescriptor:td];
            auto srgb = [lin newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
            CHECK(lin && srgb);
            IBStats st{};
            attachInspector(st, true);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = lin;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoFour];
            [enc setFragmentTexture:lin atIndex:8];
            [enc setFragmentTexture:srgb atIndex:3];
            [enc setFragmentTexture:aux atIndex:20];
            [enc setFragmentTexture:aux atIndex:1];
            [enc setFragmentSamplerState:sampler atIndex:6];
            [enc setFragmentSamplerState:sampler atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 2 && st.a2dBlits == 2 && st.gmemDraws == 1 && st.fourTables.size() == 1);
            const auto &tbl = st.fourTables[0];
            uint64_t addrs[2]{};
            uint32_t srgbBits[2]{};
            unsigned found = 0;
            const uint64_t rtAddr = lin.backing->gpuAddress();
            for (unsigned i = 0; i < 4; ++i) {
                const uint32_t *e = tbl.data() + i * 16;
                const uint64_t addr = e[0] | (uint64_t(e[1] & 0x1ffffu) << 32);
                const uint32_t w = e[2] & 0x7fffu, h = e[2] >> 15;
                CHECK(addr != rtAddr);
                if (w == 128 && h == 64 && found < 2) {
                    addrs[found] = addr;
                    srgbBits[found] = e[4] & 0x20u;
                    ++found;
                }
            }
            CHECK(found == 2 && addrs[0] != addrs[1] && (srgbBits[0] ^ srgbBits[1]) == 0x20u);
        }
        ch->inspect = nullptr;
    }

    // T5: Color0 + memoryless Stencil8 (!prior Clear, prior written stencil spill, prior unwritten stencil, unretained).
    for (bool unretained : {false, true}) @autoreleasepool {
        auto cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:128 height:64 mipmapped:NO];
        cd.storageMode = MTLStorageModePrivate;
        cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        auto color = [dev newTextureWithDescriptor:cd];
        auto sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
                                                                     width:128 height:64 mipmapped:NO];
        sd.storageMode = MTLStorageModeMemoryless;
        sd.usage = MTLTextureUsageRenderTarget;
        auto memStencil = [dev newTextureWithDescriptor:sd];
        CHECK(color && memStencil && !memStencil.allocatedSize);
        auto writeDS = [MTLDepthStencilDescriptor new];
        writeDS.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
        auto writeState = [dev newDepthStencilStateWithDescriptor:writeDS];
        auto testDS = [MTLDepthStencilDescriptor new];
        testDS.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
        auto testState = [dev newDepthStencilStateWithDescriptor:testDS];
        CHECK(writeState && testState);

        // T5a: !prior Clear + memoryless Stencil8 -> pure color0 clear (no stencil), 1 copy, 1 draw with memoryless stencil.
        {
            IBStats st{};
            attachInspector(st);
            auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            @autoreleasepool {
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = color;
                pass.loadAction = MTLLoadActionClear;
                pass.storeAction = MTLStoreActionStore;
                pass.stencilTexture = memStencil;
                pass.stencilLoadAction = MTLLoadActionClear;
                pass.stencilStoreAction = MTLStoreActionDontCare;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:psoStencilSample];
                [enc setDepthStencilState:testState];
                [enc setFragmentTexture:color atIndex:3];
                [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
            }
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.gmemClears == 1 && st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemPassCount == 1 && st.gmemDraws == 1);
            CHECK(st.passes.size() == 2);
            CHECK(!st.passes[0].stencilBuffer[0]);
            const uint64_t sBase = st.passes[1].stencilBuffer[3] | (uint64_t(st.passes[1].stencilBuffer[4]) << 32);
            CHECK(st.passes[1].stencilBuffer[0] && !sBase);
        }
        // T5b: prior writes stencil mask, then backdrop samples color0 -> spills stencil to Private BO & reloads it.
        {
            IBStats st{};
            attachInspector(st);
            auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            @autoreleasepool {
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = color;
                pass.loadAction = MTLLoadActionClear;
                pass.storeAction = MTLStoreActionStore;
                pass.stencilTexture = memStencil;
                pass.stencilLoadAction = MTLLoadActionClear;
                pass.stencilStoreAction = MTLStoreActionDontCare;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:psoStencilDraw];
                [enc setDepthStencilState:writeState];
                [enc setStencilReferenceValue:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc setRenderPipelineState:psoStencilSample];
                [enc setDepthStencilState:testState];
                [enc setFragmentTexture:color atIndex:3];
                [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
            }
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemPassCount == 2 && st.gmemDraws == 2);
            CHECK(st.passes.size() == 2);
            const uint64_t s1 = st.passes[0].stencilBuffer[3] | (uint64_t(st.passes[0].stencilBuffer[4]) << 32);
            const uint64_t s2 = st.passes[1].stencilBuffer[3] | (uint64_t(st.passes[1].stencilBuffer[4]) << 32);
            CHECK(s1 && s1 == s2);
            CHECK(st.passes[0].stores == 2 * st.passes[0].starts);
            CHECK(st.passes[1].loads == 2 * st.passes[1].starts && st.passes[1].stores == st.passes[1].starts);
        }
        // T5c: prior does NOT write stencil -> zero spill allocation.
        if (!unretained) {
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = color;
            pass.loadAction = MTLLoadActionClear;
            pass.storeAction = MTLStoreActionStore;
            pass.stencilTexture = memStencil;
            pass.stencilLoadAction = MTLLoadActionClear;
            pass.stencilStoreAction = MTLStoreActionDontCare;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoStencilDraw];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc setRenderPipelineState:psoStencilSample];
            [enc setFragmentTexture:color atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.gmemPassCount == 2 && st.gmemDraws == 2 && st.passes.size() == 2);
            const uint64_t s1 = st.passes[0].stencilBuffer[3] | (uint64_t(st.passes[0].stencilBuffer[4]) << 32);
            const uint64_t s2 = st.passes[1].stencilBuffer[3] | (uint64_t(st.passes[1].stencilBuffer[4]) << 32);
            CHECK(!s1 && !s2 && st.passes[0].stores == st.passes[0].starts && st.passes[1].loads == st.passes[1].starts);
        }
        ch->inspect = nullptr;
    }

    // T6: Shared BGR10A2Unorm (CP_MEMCPY), Private RG16Float (GMEM copyImage), Private R8Unorm disjoint mip.
    @autoreleasepool {
        // Shared BGR10A2Unorm -> CP_MEMCPY LinearBlit.
        {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm
                                                                         width:128 height:64 mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto tenBit = [dev newTextureWithDescriptor:td];
            CHECK(tenBit);
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = tenBit;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoBGR10];
            [enc setFragmentTexture:tenBit atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.linearBlits == 1 && !st.a2dIBs && !st.gmemCopyImages && st.gmemDraws == 1);
        }
        // Private RG16Float -> GMEM copyImage.
        {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                         width:128 height:64 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto rg16 = [dev newTextureWithDescriptor:td];
            CHECK(rg16);
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = rg16;
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoRG16F];
            [enc setFragmentTexture:rg16 atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.gmemCopyImages == 1 && !st.a2dIBs && !st.linearBlits && st.gmemPassCount == 1 && st.gmemDraws == 1);
        }
        // Private R8Unorm 4-level mipRoot disjoint mip feedback (1-level Shared snapshot avoids mask-usage).
        {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                         width:128 height:64 mipmapped:YES];
            td.mipmapLevelCount = 4;
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto r8 = [dev newTextureWithDescriptor:td];
            auto mip0 = [r8 newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm textureType:MTLTextureType2D
                                                   levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
            auto mip2 = [r8 newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm textureType:MTLTextureType2D
                                                   levels:NSMakeRange(2, 1) slices:NSMakeRange(0, 1)];
            CHECK(r8 && mip0 && mip2);
            IBStats st{};
            attachInspector(st);
            auto cmd = [queue commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = mip2;
            pass.loadAction = MTLLoadActionDontCare;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(enc);
            [enc setRenderPipelineState:psoR8];
            [enc setFragmentTexture:mip0 atIndex:3];
            [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.blitSizes[0].first == 128 && st.blitSizes[0].second == 64 &&
                  st.gmemPassCount == 1 && st.gmemDraws == 1);
        }
        ch->inspect = nullptr;
    }

    // T7: MRT feedback snapshots (color0 BGRA8 + memoryless color1/color2, same-size & oversized crop,
    //     fetch=1/2/7, !prior Load/Clear zero-spill, prior resumeAfterBarrier spill + multi-draw reuse,
    //     dual non-memoryless MRT self-sampling, selective DontCare, extended view formats, retained & unretained).
    @autoreleasepool {
        auto fsResetLayers = [lib newFunctionWithName:@"resetLayers"];
        auto fsFetchSamplers = [lib newFunctionWithName:@"airFetchSamplers"];
        auto fsFetchMRT = [lib newFunctionWithName:@"airFetchMRT"];
        CHECK(fsResetLayers && fsFetchSamplers && fsFetchMRT);
        auto compiler = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        CHECK(compiler && !err);
        auto fnDesc = [&](NSString *name) {
            auto entry = [MTL4LibraryFunctionDescriptor new];
            entry.library = (id)lib;
            entry.name = name;
            return entry;
        };

        // 2-target MRT PSOs: color(0)=BGRA8Unorm, color(1)=RGBA16Float.
        auto makeMrt2 = [&](xMetalFunction *vs, xMetalFunction *fs, MTLColorWriteMask c1Mask,
                            MTLPixelFormat c1Fmt = MTLPixelFormatRGBA16Float) {
            auto rp = [MTLRenderPipelineDescriptor new];
            rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            rp.colorAttachments[1].pixelFormat = c1Fmt;
            rp.colorAttachments[1].writeMask = c1Mask;
            NSError *e = nil;
            auto pso = [dev newRenderPipelineStateWithDescriptor:rp vertexFunction:vs fragmentFunction:fs error:&e];
            if (e) std::fprintf(stderr, "T7 MRT2 PSO err: %s\n", e.description.UTF8String);
            CHECK(pso && !e);
            return pso;
        };
        auto psoMrtWrite = makeMrt2(vsFull, fsResetLayers, MTLColorWriteMaskAll);
        auto psoMrtGlass = makeMrt2(vsFull, fsGlass, MTLColorWriteMaskNone);
        auto psoMrtFetch1 = makeMrt2(vsFull, fsFetchSamplers, MTLColorWriteMaskNone);
        auto psoDualWrite = makeMrt2(vsFull, fsResetLayers, MTLColorWriteMaskAll, MTLPixelFormatBGRA8Unorm);
        auto psoDualGlass = makeMrt2(vsFull, fsGlass, MTLColorWriteMaskNone, MTLPixelFormatBGRA8Unorm);
        auto psoDualFour = makeMrt2(vsFull, fsFour, MTLColorWriteMaskNone, MTLPixelFormatBGRA8Unorm);

        // fetch=2 PSO: logical color(0)=RGBA16Float mapped to physical color(1) memoryless; logical color(1)=BGRA8.
        auto m4Desc = [MTL4RenderPipelineDescriptor new];
        m4Desc.vertexFunctionDescriptor = fnDesc(@"airFullscreen");
        m4Desc.fragmentFunctionDescriptor = fnDesc(@"airFetchSamplers");
        m4Desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        m4Desc.colorAttachments[1].pixelFormat = MTLPixelFormatBGRA8Unorm;
        m4Desc.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
        m4Desc.colorAttachmentMappingState = MTL4LogicalToPhysicalColorAttachmentMappingStateInherited;
        auto psoMrtFetch2 = [compiler newRenderPipelineStateWithDescriptor:m4Desc compilerTaskOptions:nil error:&err];
        if (err) std::fprintf(stderr, "T7 fetch=2 PSO err: %s\n", err.description.UTF8String);
        CHECK(psoMrtFetch2 && !err);
        auto mapFetch2 = [MTLLogicalToPhysicalColorAttachmentMap new];
        [mapFetch2 setPhysicalIndex:1 forLogicalIndex:0];
        [mapFetch2 setPhysicalIndex:0 forLogicalIndex:1];

        // 3-target MRT PSOs: color(0)=BGRA8Unorm, color(1)=RGBA16Float, color(2)=R16Float (fetch=7 includes bits 0+1).
        auto rp3Write = [MTLRenderPipelineDescriptor new];
        rp3Write.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        rp3Write.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
        rp3Write.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
        rp3Write.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
        auto psoMrt3Write = [dev newRenderPipelineStateWithDescriptor:rp3Write vertexFunction:vsFull
                                                     fragmentFunction:fsResetLayers error:&err];
        CHECK(psoMrt3Write && !err);
        auto rp3Fetch = [MTLRenderPipelineDescriptor new];
        rp3Fetch.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        rp3Fetch.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
        rp3Fetch.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
        rp3Fetch.colorAttachments[2].pixelFormat = MTLPixelFormatR16Float;
        rp3Fetch.colorAttachments[2].writeMask = MTLColorWriteMaskNone;
        auto psoMrt3Fetch = [dev newRenderPipelineStateWithDescriptor:rp3Fetch vertexFunction:vsFull
                                                     fragmentFunction:fsFetchMRT error:&err];
        CHECK(psoMrt3Fetch && !err);

        auto inBO = [](uint64_t addr, xMetalTexture *tex) -> bool {
            const uint64_t base = tex.backing->gpuAddress();
            return addr >= base && addr < base + tex.allocatedSize;
        };
        auto transferBase = [](const a8xx_test::PassTrace &pass, uint32_t id, uint32_t op) -> uint64_t {
            uint64_t found = 0;
            for (const auto &tr : pass.transfers) {
                if (((tr.operation >> 12) & 15u) == id && (tr.operation & 3u) == op) {
                    if (found) CHECK(found == tr.base);
                    found = tr.base;
                }
            }
            return found;
        };

        auto auxDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                          width:64 height:64 mipmapped:NO];
        auxDesc.storageMode = MTLStorageModeShared;
        auxDesc.usage = MTLTextureUsageShaderRead;
        auto aux = [dev newTextureWithDescriptor:auxDesc];
        CHECK(aux);

        for (bool unretained : {false, true}) @autoreleasepool {
            // T7a: color(0) BGRA8 + color(1) memoryless (same-size 128x64), !prior Load & Clear -> ZERO spill.
            auto c0d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                          width:128 height:64 mipmapped:NO];
            c0d.storageMode = MTLStorageModePrivate;
            c0d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            auto color0 = [dev newTextureWithDescriptor:c0d];
            auto color0SRGB = [color0 newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
            auto m1d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                          width:128 height:64 mipmapped:NO];
            m1d.storageMode = MTLStorageModeMemoryless;
            m1d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto mem1 = [dev newTextureWithDescriptor:m1d];
            CHECK(color0 && color0SRGB && mem1 && !mem1.allocatedSize);
            const uint64_t c0Addr = color0.backing->gpuAddress();

            // T7a-1: !prior Load + sRGB view alias + memoryless color(1) -> zero spill, zero clear.
            {
                IBStats st{};
                attachInspector(st);
                auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                @autoreleasepool {
                    auto pass = [xMetalRenderPassDescriptor new];
                    pass.colorTexture = color0;
                    pass.loadAction = MTLLoadActionLoad;
                    pass.storeAction = MTLStoreActionStore;
                    pass.secondaryColorTexture = mem1;
                    pass.secondaryLoadAction = MTLLoadActionClear;
                    pass.secondaryStoreAction = MTLStoreActionDontCare;
                    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                    CHECK(enc);
                    [enc setRenderPipelineState:psoMrtGlass];
                    [enc setFragmentTexture:color0SRGB atIndex:3];
                    [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                }
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(!st.gmemClears && st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemPassCount == 1 && st.gmemDraws == 1);
                CHECK(st.passes.size() == 1);
                CHECK(st.passes[0].loads == st.passes[0].starts && st.passes[0].stores == st.passes[0].starts);
                CHECK(inBO(transferBase(st.passes[0], 0, 3), color0) && inBO(transferBase(st.passes[0], 0, 0), color0));
                CHECK(!transferBase(st.passes[0], 1, 3) && !transferBase(st.passes[0], 1, 0));
            }
            // T7a-2: !prior Clear + fetch=2 (physical color(1) memoryless) + self-sample color(0) -> single clear, zero spill.
            {
                IBStats st{};
                attachInspector(st);
                auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                @autoreleasepool {
                    auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (id)color0;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rp.colorAttachments[1].texture = (id)mem1;
                    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                    rp.supportColorAttachmentMapping = YES;
                    auto enc = [cmd replayRenderPass:rp];
                    CHECK(enc);
                    [enc setRenderPipelineState:(xMetalRenderPipelineState *)psoMrtFetch2];
                    [enc setColorAttachmentMap:mapFetch2];
                    [enc setFragmentTexture:color0 atIndex:7];
                    [enc setFragmentSamplerState:sampler atIndex:6];
                    [enc setFragmentSamplerState:sampler atIndex:3];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                }
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(st.gmemClears == 1 && st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemPassCount == 1 && st.gmemDraws == 1);
                CHECK(st.passes.size() == 2);
                CHECK(st.passes[0].clears == st.passes[0].starts && st.passes[0].stores == st.passes[0].starts &&
                      !st.passes[0].loads && inBO(transferBase(st.passes[0], 0, 0), color0));
                CHECK(st.passes[1].loads == st.passes[1].starts && st.passes[1].stores == st.passes[1].starts &&
                      st.passes[1].clears == st.passes[1].starts);
                CHECK(inBO(transferBase(st.passes[1], 0, 3), color0) && inBO(transferBase(st.passes[1], 0, 0), color0));
                CHECK(!transferBase(st.passes[1], 1, 3) && !transferBase(st.passes[1], 1, 0));
            }
            // T7b: prior writes color(0)+color(1) memoryless -> Draw 2 self-samples color(0) with fetch=2 (spills color(1))
            //      -> Draw 3 self-samples color(0) again with fetch=1 (reuses same spill BO, discards at end).
            {
                IBStats st{};
                attachInspector(st);
                auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                @autoreleasepool {
                    auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (id)color0;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rp.colorAttachments[1].texture = (id)mem1;
                    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                    rp.supportColorAttachmentMapping = YES;
                    auto enc = [cmd replayRenderPass:rp];
                    CHECK(enc);
                    [enc setRenderPipelineState:psoMrtWrite];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc setRenderPipelineState:(xMetalRenderPipelineState *)psoMrtFetch2];
                    [enc setColorAttachmentMap:mapFetch2];
                    [enc setFragmentTexture:color0 atIndex:7];
                    [enc setFragmentSamplerState:sampler atIndex:6];
                    [enc setFragmentSamplerState:sampler atIndex:3];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc setColorAttachmentMap:nil];
                    [enc setRenderPipelineState:psoMrtFetch1];
                    [enc setFragmentTexture:color0 atIndex:7];
                    [enc setFragmentSamplerState:sampler atIndex:6];
                    [enc setFragmentSamplerState:sampler atIndex:3];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                }
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(!st.gmemClears && st.a2dIBs == 2 && st.a2dBlits == 2 && st.gmemPassCount == 3 && st.gmemDraws == 3);
                CHECK(st.passes.size() == 3);
                CHECK(st.passes[0].stores == 2 * st.passes[0].starts);
                CHECK(st.passes[1].loads == 2 * st.passes[1].starts && st.passes[1].stores == 2 * st.passes[1].starts);
                CHECK(st.passes[2].loads == 2 * st.passes[2].starts && st.passes[2].stores == st.passes[2].starts);
                const uint64_t spill0 = transferBase(st.passes[0], 1, 0);
                const uint64_t spill1Load = transferBase(st.passes[1], 1, 3);
                const uint64_t spill1Store = transferBase(st.passes[1], 1, 0);
                const uint64_t spill2Load = transferBase(st.passes[2], 1, 3);
                CHECK(spill0 && !inBO(spill0, color0) && spill0 == spill1Load && spill0 == spill1Store && spill0 == spill2Load);
                CHECK(!transferBase(st.passes[2], 1, 0));
            }
            // T7c: Oversized cropped memoryless MRT (color(0) 256x128 mip level=1 -> 128x64,
            //      color(1) 256x128 RGBA16F mem, color(2) 256x128 R16F mem) with airFetchMRT (fetch=7).
            {
                auto mipDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:256 height:128 mipmapped:YES];
                mipDesc.mipmapLevelCount = 4;
                mipDesc.storageMode = MTLStorageModePrivate;
                mipDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto bgraMip = [dev newTextureWithDescriptor:mipDesc];
                auto mip1 = [bgraMip newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm textureType:MTLTextureType2D
                                                            levels:NSMakeRange(1, 1) slices:NSMakeRange(0, 1)];
                auto ov1d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                               width:256 height:128 mipmapped:NO];
                ov1d.storageMode = MTLStorageModeMemoryless;
                ov1d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto ovMem1 = [dev newTextureWithDescriptor:ov1d];
                auto ov2d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                               width:256 height:128 mipmapped:NO];
                ov2d.storageMode = MTLStorageModeMemoryless;
                ov2d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto ovMem2 = [dev newTextureWithDescriptor:ov2d];
                CHECK(bgraMip && mip1 && ovMem1 && ovMem2 && !ovMem1.allocatedSize && !ovMem2.allocatedSize);

                // T7c-1: !prior Clear + oversized memoryless + airFetchMRT -> single 128x64 clear + 128x64 A2D + zero spill.
                {
                    IBStats st{};
                    attachInspector(st);
                    auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                    @autoreleasepool {
                        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                        rp.colorAttachments[0].texture = (id)bgraMip;
                        rp.colorAttachments[0].level = 1;
                        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        rp.colorAttachments[1].texture = (id)ovMem1;
                        rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                        rp.colorAttachments[2].texture = (id)ovMem2;
                        rp.colorAttachments[2].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[2].storeAction = MTLStoreActionDontCare;
                        rp.renderTargetWidth = 128;
                        rp.renderTargetHeight = 64;
                        auto enc = [cmd replayRenderPass:rp];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoMrt3Fetch];
                        [enc setFragmentTexture:mip1 atIndex:4];
                        [enc setFragmentSamplerState:sampler atIndex:2];
                        [enc setFragmentSamplerState:sampler atIndex:6];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                    CHECK(st.gmemClears == 1 && st.a2dIBs == 1 && st.a2dBlits == 1 &&
                          st.blitSizes[0].first == 128 && st.blitSizes[0].second == 64 &&
                          st.gmemPassCount == 1 && st.gmemDraws == 1 && st.passes.size() == 2);
                    CHECK(st.passes[1].loads == st.passes[1].starts && st.passes[1].stores == st.passes[1].starts);
                    CHECK(!transferBase(st.passes[1], 1, 0) && !transferBase(st.passes[1], 2, 0));
                }
                // T7c-2: prior writes color(0)+color(1) then airFetchMRT self-samples mip1 -> spills both oversized memoryless targets.
                {
                    IBStats st{};
                    attachInspector(st);
                    auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                    @autoreleasepool {
                        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
                        rp.colorAttachments[0].texture = (id)bgraMip;
                        rp.colorAttachments[0].level = 1;
                        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        rp.colorAttachments[1].texture = (id)ovMem1;
                        rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
                        rp.colorAttachments[2].texture = (id)ovMem2;
                        rp.colorAttachments[2].loadAction = MTLLoadActionClear;
                        rp.colorAttachments[2].storeAction = MTLStoreActionDontCare;
                        rp.renderTargetWidth = 128;
                        rp.renderTargetHeight = 64;
                        auto enc = [cmd replayRenderPass:rp];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoMrt3Write];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc setRenderPipelineState:psoMrt3Fetch];
                        [enc setFragmentTexture:mip1 atIndex:4];
                        [enc setFragmentSamplerState:sampler atIndex:2];
                        [enc setFragmentSamplerState:sampler atIndex:6];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                    CHECK(!st.gmemClears && st.a2dIBs == 1 && st.a2dBlits == 1 &&
                          st.blitSizes[0].first == 128 && st.blitSizes[0].second == 64 &&
                          st.gmemPassCount == 2 && st.gmemDraws == 2 && st.passes.size() == 2);
                    CHECK(st.passes[0].stores == 3 * st.passes[0].starts);
                    CHECK(st.passes[1].loads == 3 * st.passes[1].starts && st.passes[1].stores == st.passes[1].starts);
                    const uint64_t sp1 = transferBase(st.passes[0], 1, 0);
                    const uint64_t sp2 = transferBase(st.passes[0], 2, 0);
                    CHECK(sp1 && sp2 && sp1 != sp2 &&
                          sp1 == transferBase(st.passes[1], 1, 3) && sp2 == transferBase(st.passes[1], 2, 3));
                }
            }
            // T7d: Dual non-memoryless MRT self-sampling (color(0) + color(1) both BGRA8 Private).
            {
                auto c1 = [dev newTextureWithDescriptor:c0d];
                CHECK(c1);
                const uint64_t c1Addr = c1.backing->gpuAddress();
                // T7d-1: !prior Clear on both -> airFour self-samples both color(0) & color(1) in one draw.
                {
                    IBStats st{};
                    attachInspector(st, true);
                    auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                    @autoreleasepool {
                        auto pass = [xMetalRenderPassDescriptor new];
                        pass.colorTexture = color0;
                        pass.loadAction = MTLLoadActionClear;
                        pass.storeAction = MTLStoreActionStore;
                        pass.secondaryColorTexture = c1;
                        pass.secondaryLoadAction = MTLLoadActionClear;
                        pass.secondaryStoreAction = MTLStoreActionStore;
                        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoDualFour];
                        [enc setFragmentTexture:color0 atIndex:8];
                        [enc setFragmentTexture:c1 atIndex:3];
                        [enc setFragmentTexture:aux atIndex:20];
                        [enc setFragmentTexture:aux atIndex:1];
                        [enc setFragmentSamplerState:sampler atIndex:6];
                        [enc setFragmentSamplerState:sampler atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                    CHECK(st.gmemClears == 2 && st.a2dIBs == 2 && st.a2dBlits == 2 &&
                          st.gmemPassCount == 1 && st.gmemDraws == 1 && st.fourTables.size() == 1);
                    uint64_t snapAddrs[2]{};
                    unsigned found = 0;
                    for (unsigned i = 0; i < 4; ++i) {
                        const uint32_t *e = st.fourTables[0].data() + i * 16;
                        const uint64_t addr = e[0] | (uint64_t(e[1] & 0x1ffffu) << 32);
                        const uint32_t tw = e[2] & 0x7fffu, th = e[2] >> 15;
                        CHECK(addr != c0Addr && addr != c1Addr);
                        if (tw == 128 && th == 64 && found < 2) snapAddrs[found++] = addr;
                    }
                    CHECK(found == 2 && snapAddrs[0] && snapAddrs[1] && snapAddrs[0] != snapAddrs[1]);
                }
                // T7d-2: !prior color(0)=Load, color(1)=Clear, sampling ONLY color(1) -> clears only logical slot 1.
                {
                    IBStats st{};
                    attachInspector(st);
                    auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                    @autoreleasepool {
                        auto pass = [xMetalRenderPassDescriptor new];
                        pass.colorTexture = color0;
                        pass.loadAction = MTLLoadActionLoad;
                        pass.storeAction = MTLStoreActionStore;
                        pass.secondaryColorTexture = c1;
                        pass.secondaryLoadAction = MTLLoadActionClear;
                        pass.secondaryStoreAction = MTLStoreActionStore;
                        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoDualGlass];
                        [enc setFragmentTexture:c1 atIndex:3];
                        [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                    CHECK(st.gmemClears == 1 && st.a2dIBs == 1 && st.a2dBlits == 1 &&
                          st.gmemPassCount == 1 && st.gmemDraws == 1 && st.passes.size() == 2);
                    CHECK(inBO(transferBase(st.passes[0], 0, 0), c1));
                    CHECK(st.passes[1].loads == 2 * st.passes[1].starts && st.passes[1].stores == 2 * st.passes[1].starts);
                }
                // T7d-3: prior writes both color(0) & color(1), then airFour self-samples both.
                {
                    IBStats st{};
                    attachInspector(st, true);
                    auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                    @autoreleasepool {
                        auto pass = [xMetalRenderPassDescriptor new];
                        pass.colorTexture = color0;
                        pass.loadAction = MTLLoadActionClear;
                        pass.storeAction = MTLStoreActionStore;
                        pass.secondaryColorTexture = c1;
                        pass.secondaryLoadAction = MTLLoadActionClear;
                        pass.secondaryStoreAction = MTLStoreActionStore;
                        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoDualWrite];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc setRenderPipelineState:psoDualFour];
                        [enc setFragmentTexture:color0 atIndex:8];
                        [enc setFragmentTexture:c1 atIndex:3];
                        [enc setFragmentTexture:aux atIndex:20];
                        [enc setFragmentTexture:aux atIndex:1];
                        [enc setFragmentSamplerState:sampler atIndex:6];
                        [enc setFragmentSamplerState:sampler atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                    CHECK(!st.gmemClears && st.a2dIBs == 2 && st.a2dBlits == 2 &&
                          st.gmemPassCount == 2 && st.gmemDraws == 2 && st.fourTables.size() == 1);
                    uint64_t snapAddrs[2]{};
                    unsigned found = 0;
                    for (unsigned i = 0; i < 4; ++i) {
                        const uint32_t *e = st.fourTables[0].data() + i * 16;
                        const uint64_t addr = e[0] | (uint64_t(e[1] & 0x1ffffu) << 32);
                        const uint32_t tw = e[2] & 0x7fffu, th = e[2] >> 15;
                        CHECK(addr != c0Addr && addr != c1Addr);
                        if (tw == 128 && th == 64 && found < 2) snapAddrs[found++] = addr;
                    }
                    CHECK(found == 2 && snapAddrs[0] && snapAddrs[1] && snapAddrs[0] != snapAddrs[1]);
                }
                // T7d-4: Selective DontCare (!prior): color(0)=Load + color(1)=DontCare -> sampling color(0) succeeds, color(1) fails.
                if (!unretained) {
                    {
                        IBStats st{};
                        attachInspector(st);
                        auto cmd = [queue commandBuffer];
                        auto pass = [xMetalRenderPassDescriptor new];
                        pass.colorTexture = color0;
                        pass.loadAction = MTLLoadActionLoad;
                        pass.storeAction = MTLStoreActionStore;
                        pass.secondaryColorTexture = c1;
                        pass.secondaryLoadAction = MTLLoadActionDontCare;
                        pass.secondaryStoreAction = MTLStoreActionStore;
                        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoDualGlass];
                        [enc setFragmentTexture:color0 atIndex:3];
                        [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                        [cmd commit];
                        [cmd waitUntilCompleted];
                        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                        CHECK(st.a2dIBs == 1 && st.gmemDraws == 1);
                    }
                    {
                        auto cmd = [queue commandBuffer];
                        auto pass = [xMetalRenderPassDescriptor new];
                        pass.colorTexture = color0;
                        pass.loadAction = MTLLoadActionLoad;
                        pass.storeAction = MTLStoreActionStore;
                        pass.secondaryColorTexture = c1;
                        pass.secondaryLoadAction = MTLLoadActionDontCare;
                        pass.secondaryStoreAction = MTLStoreActionStore;
                        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                        CHECK(enc);
                        [enc setRenderPipelineState:psoDualGlass];
                        [enc setFragmentTexture:c1 atIndex:3];
                        [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                        [cmd commit];
                        [cmd waitUntilCompleted];
                        CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
                    }
                }
            }
            ch->inspect = nullptr;
        }

        // T7e: Extended view format compatibility (Private R8Unorm <-> R8Unorm_sRGB, Shared RGBA16Float <-> RGBA16Unorm).
        @autoreleasepool {
            auto r8d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                          width:128 height:64 mipmapped:NO];
            r8d.storageMode = MTLStorageModePrivate;
            r8d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            auto r8Tex = [dev newTextureWithDescriptor:r8d];
            auto r8SRGB = [r8Tex newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm_sRGB];
            CHECK(r8Tex && r8SRGB && r8SRGB.backing == r8Tex.backing);
            {
                IBStats st{};
                attachInspector(st);
                auto cmd = [queue commandBuffer];
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = r8Tex;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:psoR8];
                [enc setFragmentTexture:r8SRGB atIndex:3];
                [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(st.a2dIBs == 1 && st.a2dBlits == 1 && st.gmemDraws == 1);
            }
            auto rg8d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm
                                                                          width:128 height:64 mipmapped:NO];
            rg8d.storageMode = MTLStorageModeShared;
            rg8d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            auto rg8Tex = [dev newTextureWithDescriptor:rg8d];
            auto rg8SRGB = [rg8Tex newTextureViewWithPixelFormat:MTLPixelFormatRG8Unorm_sRGB];
            auto psoRG8 = makePSO(MTLPixelFormatRG8Unorm, fsGlass);
            CHECK(rg8Tex && rg8SRGB && rg8SRGB.backing == rg8Tex.backing && psoRG8);
            {
                IBStats st{};
                attachInspector(st);
                auto cmd = [queue commandBuffer];
                auto pass = [xMetalRenderPassDescriptor new];
                pass.colorTexture = rg8Tex;
                pass.loadAction = MTLLoadActionLoad;
                pass.storeAction = MTLStoreActionStore;
                auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(enc);
                [enc setRenderPipelineState:psoRG8];
                [enc setFragmentTexture:rg8SRGB atIndex:3];
                [enc setFragmentBytes:&scale length:sizeof(scale) atIndex:2];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(st.linearBlits == 1 && !st.a2dIBs && st.gmemDraws == 1);
            }
            ch->inspect = nullptr;
        }
    }

    psoBGRA = psoBGRAsRGB = psoFour = psoStencilDraw = psoStencilSample = psoBGR10 = psoRG16F = psoR8 = nil;
    sampler = nil;
    vsFull = fsGlass = fsFour = fsQuad = nil;
    lib = nil;
    queue = nil;
    }
    CHECK(!dev.session->close());
    std::puts("PASS T1-T7 feedback snapshots: mip pyramid, incremental refresh, sRGB/linear, multi-slot, memoryless stencil spill, BGR10A2/RG16F/R8, MRT memoryless & dual-RT");
}

void renewDisplay(NSString *dir, IOSurfaceRef surface, MTLTextureDescriptor *desc)
{
    Log log;
    auto dev = open(log,surface,"wc-renew");
    @autoreleasepool {
        auto image = [dev newTextureWithDescriptor:desc iosurface:surface plane:0];
        CHECK(image && log.maps == 1);
        for (unsigned frame=0; frame<5; ++frame) @autoreleasepool {
            auto cmd = triangle(dev,surface,dir,true,image);
            bool rejected = frame == 1 || frame == 3;
            if (!rejected) dispatch_semaphore_signal(log.leave);
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == (rejected ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted));
            CHECK(bool(cmd.submittedFence) == !rejected && bool(cmd.error) == rejected);
            if (!rejected) CHECK(cmd.submittedFence == frame/2+1);
            CHECK(IOSurfaceGetUseCount(surface) == 1);
        }
        CHECK(log.refusals == 4 && log.frees == 5 && log.inspections == 3 && log.events.submissions == 3);
    }
    CHECK(!dev.session->close() && log.imports == 6 && log.maps == 6 && log.frees == 6);
    CHECK(!IOSurfaceGetUseCount(surface));
    std::puts("PASS WC display rejection, denied remap, one successful renewal, bounded retry, 3 retired frames");
}

void halfFloatCompositor(NSString *dir)
{
    for (NSUInteger height : {2772,2752}) {
        auto d = targetDescriptor(1272,height);
        d.pixelFormat = MTLPixelFormatRGBA16Float;
        d.usage |= MTLTextureUsageShaderRead;
        auto bytes = (10176*height + 4095) & ~NSUInteger(4095);
        auto narrow = makeImage(1272,height,10176,bytes,0,0x52476841,false,true,8);
        CHECK(narrow && IOSurfaceGetBytesPerRow(narrow) == 10176 && IOSurfaceGetAllocSize(narrow) == bytes);
        compositor(dir,narrow);
        if (height == 2772) renewDisplay(dir,narrow,d);
        CFRelease(narrow);
        // 16 KiB OS-page-rounded compact RGhA (slack < 16384: 5376 for 2772, 12288 for 2752) MUST succeed.
        auto bytes16k = (10176*height + 16383) & ~NSUInteger(16383);
        auto narrow16k = makeImage(1272,height,10176,bytes16k,0,0x52476841,false,true,8);
        CHECK(narrow16k && IOSurfaceGetBytesPerRow(narrow16k) == 10176 && IOSurfaceGetAllocSize(narrow16k) == bytes16k);
        compositor(dir,narrow16k);
        CFRelease(narrow16k);
        for (NSUInteger offset : {0,4096}) {
            const NSUInteger badBytes = offset ? bytes + 4096 : bytes + 16384;
            auto invalid = makeImage(1272,height,10176,badBytes,offset,0x52476841,false,true,8);
            CHECK(invalid);
            Log log;
            auto dev = open(log,invalid,"wc-ok");
            CHECK([dev minimumLinearTextureAlignmentForPixelFormat:d.pixelFormat] == 64);
            CHECK(![dev newTextureWithDescriptor:d iosurface:invalid plane:0]);
            CHECK(!log.imports && !IOSurfaceGetUseCount(invalid) && !dev.session->close());
            CFRelease(invalid);
        }
    }
    constexpr NSUInteger row = 10240;
    auto aligned = makeImage(1272,2772,row,row*2772,0,0x52476841,false,true,8);
    CHECK(aligned);
    compositor(dir,aligned);
    CFRelease(aligned);
}

void zeroCopyRealTimeCache(NSString *dir)
{
    // CA page switch. The two trailing GPU rows do not fit in the carrier.
    for (bool tamper : {false, true}) @autoreleasepool {
        auto s = makeImage(1206,2622,4864,12754944,0,0x42475241,false,false,4,kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetAllocSize(s) == 12754944 && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        stagedBGRA(dir,"staged-server",1206,2622,4864,4864,tamper,false,SurfaceElements::Declared,s);
        Log log;
        auto dev = open(log,s,"no-probe");
        @autoreleasepool {
            auto desc = targetDescriptor(1206,2622);
            desc.pixelFormat = MTLPixelFormatBGRA8Unorm;
            desc.usage = MTLTextureUsageShaderRead;
            auto input = [dev newTextureWithDescriptor:desc iosurface:s plane:0];
            CHECK(input && input.usage == MTLTextureUsageShaderRead && !log.imports && log.events.allocations == 1);
            desc.usage |= MTLTextureUsageRenderTarget;
            CHECK(![dev newTextureWithDescriptor:desc iosurface:s plane:0]);
        }
        CHECK(!IOSurfaceGetUseCount(s) && !dev.session->close());
        CFRelease(s);
    }
    std::puts("PASS staged BGRA 1206x2622 tracked render aliases, seed, padding, rights and lifetime");
    // An IOSurface cache hint alone does not prove the KMD can map its pages.
    // Only a clean unsupported response may fall back to a padded shared BO.
    {
        auto s = makeImage(w,h,stride,extent,0,0x42475241,false,false,4,kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        auto d = targetDescriptor(w,h);
        d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
        [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
        for (const std::string mode : {"no-probe", "wc-no-probe", "import-unsupported", "not-wc",
                                       "wc-not-wc", "denied", "readonly", "wrong", "import-oom"}) {
            Log log;
            auto dev = open(log,s,mode);
            const bool probe = mode != "no-probe" && mode != "wc-no-probe";
            const bool fallback = !probe || mode == "import-unsupported" || mode == "not-wc" || mode == "wc-not-wc";
            const bool mapped = probe && mode != "import-unsupported" && mode != "denied" && mode != "import-oom";
            @autoreleasepool {
                auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(bool(image) == fallback && IOSurfaceGetUseCount(s) == int(fallback));
                CHECK(log.imports == probe && log.maps == mapped && log.frees == mapped &&
                      log.events.allocations == fallback);
                if (image) CHECK(image.iosurface == s && image.isFramebufferOnly &&
                                 image.cpuCacheMode == MTLCPUCacheModeDefaultCache && image.bytesPerRow == stride);
            }
            CHECK(!IOSurfaceGetUseCount(s) && log.events.frees == log.events.allocations &&
                  !dev.currentAllocatedSize && !dev.session->close());
        }
        CFRelease(s);
    }
    stagedHalfFloat(dir,"staged-refused",1272,10176,10240,2772,kIOMapRealTimeCache,28209152);

    // 1. MercuryPosterExtension: 1272x2772 BGRA8Unorm_sRGB usage=4 surfaceCache=0x700 drawable=1 fbOnly=1
    //    -> zero-copy NC-OSH (RequireUncached), non-compositor.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241, false, false, 4, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        Log log;
        auto dev = open(log, s, "async");
        @autoreleasepool {
            auto d = targetDescriptor(1272, 2772);
            d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
            d.usage = MTLTextureUsageRenderTarget;
            [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
            [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
            auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(image && image.iosurface == s && image.bytesPerRow == 5120 &&
                  image.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB &&
                  image.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                  image.isFramebufferOnly && IOSurfaceGetUseCount(s) == 1);
            CHECK(log.imports == 1 && log.maps == 1 && !log.events.allocations);
            auto cmd = triangle(dev, s, dir, true, image);
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
        }
        CHECK(log.frees == 1 && !IOSurfaceGetUseCount(s) && !dev.session->close());
        CFRelease(s);
    }

    // 2. Unaligned MercuryPosterExtension 0x700 BGRA8Unorm_sRGB drawable=1 fbOnly=1 -> staged fallback.
    {
        auto s = makeImage(1272, 2772, 5088, 14103936, 0, 0x42475241, false, false, 4, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        Log log;
        auto dev = open(log, s, "staged-async");
        @autoreleasepool {
            auto d = targetDescriptor(1272, 2772);
            d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
            d.usage = MTLTextureUsageRenderTarget;
            [(id<SurfaceDisplayFramebuffer>)d setIsDrawable:YES];
            [(id<SurfaceDisplayFramebuffer>)d setFramebufferOnly:YES];
            auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(image && image.iosurface == s && image.bytesPerRow == 5120 &&
                  image.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                  image.isFramebufferOnly && !log.imports && log.events.allocations == 1);
        }
        CHECK(!IOSurfaceGetUseCount(s) && log.events.frees == log.events.allocations && !dev.session->close());
        CFRelease(s);
    }

    // 3. backboardd 1272x2772 RGhA surfaceCache=0x700 (both pitch=10176 compactHalfRows & pitch=10240)
    //    -> zero-copy NC-OSH (RequireUncached), no staging BO, same-device ShaderRead alias reuse.
    for (const auto [pitch, bytes] : std::array<std::pair<size_t, size_t>, 2>{{{10176, 28209152}, {10240, 28385280}}}) {
        auto s = makeImage(1272, 2772, pitch, bytes, 0, 0x52476841, false, false, 8, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache && IOSurfaceGetAllocSize(s) == bytes);
        for (const char *mode : {"wc-ok", "ok"}) {
            Log log;
            auto dev = open(log, s, mode);
            @autoreleasepool {
                CHECK(![dev newBufferWithIOSurface:s]);
                auto d = targetDescriptor(1272, 2772);
                d.pixelFormat = MTLPixelFormatRGBA16Float;
                d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto image = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(image && image.iosurface == s && image.bytesPerRow == pitch &&
                      image.cpuCacheMode == MTLCPUCacheModeWriteCombined && IOSurfaceGetUseCount(s) == 1);
                CHECK(log.imports == 1 && log.maps == 1 && !log.events.allocations);
                MTLTextureDescriptor *readDesc = [d copy];
                readDesc.usage = MTLTextureUsageShaderRead;
                auto alias = [dev newTextureWithDescriptor:readDesc iosurface:s plane:0];
                CHECK(alias && alias.backing == image.backing && alias.bytesPerRow == pitch &&
                      log.imports == 1 && log.maps == 1);
                // backboardd can reopen a live real-time half-float target during
                // a transition. Both texture objects must use the same hazard owner.
                auto same = [dev newTextureWithDescriptor:d iosurface:s plane:0];
                CHECK(same && same != image && same.backing == image.backing);
                CHECK(same.iosurface == s && same.bytesPerRow == pitch && same.usage == d.usage &&
                      same.cpuCacheMode == MTLCPUCacheModeWriteCombined && IOSurfaceGetUseCount(s)==1);
                CHECK(log.imports==1 && log.maps==1 && !log.events.allocations);
                MTLTextureDescriptor *bad = [d copy];
                bad.hazardTrackingMode=MTLHazardTrackingModeUntracked;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
                bad = [d copy];
                bad.usage=MTLTextureUsageRenderTarget;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
                bad = [d copy];
                [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES];
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
                bad = [d copy];
                bad.cpuCacheMode = MTLCPUCacheModeWriteCombined;
                CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
                Log foreign;
                auto peer = open(foreign,s,mode);
                CHECK(![peer newTextureWithDescriptor:d iosurface:s plane:0]);
                CHECK(!foreign.imports && !peer.session->close() && IOSurfaceGetUseCount(s)==1);
                image = nil;
                alias = nil;
                CHECK(same.iosurface == s && !log.frees && IOSurfaceGetUseCount(s)==1);
                auto cmd = triangle(dev,s,dir,true,same);
                [cmd commit];
                log.wait(log.entered);
                CHECK(!log.frees && IOSurfaceGetUseCount(s) == 1);
                dispatch_semaphore_signal(log.leave);
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
            }
            CHECK(log.imports == 1 && log.maps == 1 && log.frees == 1 && log.inspections == 1);
            CHECK(!IOSurfaceGetUseCount(s) && !dev.session->close());
        }
        // A read-only owner cannot be promoted to an independent writer.
        Log readLog;
        auto readDevice = open(readLog,s,"wc-ok");
        @autoreleasepool {
            auto d = targetDescriptor(1272,2772);
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.usage = MTLTextureUsageShaderRead;
            auto sampled = [readDevice newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(sampled && sampled.bytesPerRow == pitch && IOSurfaceGetUseCount(s)==1);
            d.usage |= MTLTextureUsageRenderTarget;
            CHECK(![readDevice newTextureWithDescriptor:d iosurface:s plane:0]);
            CHECK(readLog.imports==1 && readLog.maps==1 && !readLog.frees && IOSurfaceGetUseCount(s)==1);
        }
        CHECK(!IOSurfaceGetUseCount(s) && readLog.frees==1 && !readDevice.session->close());
        CFRelease(s);
    }
    std::puts("PASS real-time RGhA tracked render views share one RW mapping, without read-only promotion");

    // 3b. backboardd 1272x2772 RGhA 0x700 framebufferOnly=1 -> framebufferOnly=0
    //     and distinct IOSurfaceRef (same IOSurfaceID via IOSurfaceLookupFromMachPort) sharing.
    {
        constexpr size_t pitch = 10176, bytes = 28209152;
        auto s = makeImage(1272, 2772, pitch, bytes, 0, 0x52476841, false, false, 8, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache && IOSurfaceGetAllocSize(s) == bytes);
        mach_port_t port = IOSurfaceCreateMachPort(s);
        CHECK(port != MACH_PORT_NULL);
        IOSurfaceRef s2 = IOSurfaceLookupFromMachPort(port);
        mach_port_deallocate(mach_task_self(), port);
        CHECK(s2 && IOSurfaceGetID(s2) == IOSurfaceGetID(s));
        Log log;
        auto dev = open(log, s, "ok");
        @autoreleasepool {
            auto fbDesc = targetDescriptor(1272, 2772);
            fbDesc.pixelFormat = MTLPixelFormatRGBA16Float;
            fbDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<SurfaceDisplayFramebuffer>)fbDesc setFramebufferOnly:YES];
            auto first = [dev newTextureWithDescriptor:fbDesc iosurface:s plane:0];
            CHECK(first && first.isFramebufferOnly && first.backing &&
                  first.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                  log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);

            // Reopen with framebufferOnly=0, usage=5 on same IOSurfaceRef -> shares backing!
            MTLTextureDescriptor *rwDesc = [fbDesc copy];
            [(id<SurfaceDisplayFramebuffer>)rwDesc setFramebufferOnly:NO];
            auto second = [dev newTextureWithDescriptor:rwDesc iosurface:s plane:0];
            CHECK(second && !second.isFramebufferOnly && second.backing == first.backing &&
                  log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);

            // Reopen using the distinct lookup IOSurfaceRef for the exact same IOSurfaceID!
            if (IOSurfaceGetBaseAddress(s2) == IOSurfaceGetBaseAddress(s)) {
                auto third = [dev newTextureWithDescriptor:rwDesc iosurface:s2 plane:0];
                CHECK(third && third.backing == first.backing &&
                      log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);
            }

            // Security invariants still strictly enforced: drawable, untracked, cross-session rejected.
            MTLTextureDescriptor *bad = [rwDesc copy];
            [(id<SurfaceDisplayFramebuffer>)bad setIsDrawable:YES];
            CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            bad = [rwDesc copy];
            bad.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            CHECK(![dev newTextureWithDescriptor:bad iosurface:s plane:0]);
            Log foreign;
            auto peer = open(foreign, s, "ok");
            CHECK(![peer newTextureWithDescriptor:rwDesc iosurface:s plane:0]);
            CHECK(![peer newTextureWithDescriptor:rwDesc iosurface:s2 plane:0]);
            CHECK(!foreign.imports && !peer.session->close());

            auto cmd = triangle(dev, s, dir, true, second);
            [cmd commit];
            log.wait(log.entered);
            dispatch_semaphore_signal(log.leave);
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
        }
        CHECK(log.imports == 1 && log.maps == 1 && log.frees == 1 && !IOSurfaceGetUseCount(s) && !dev.session->close());

        // Read-only ShaderRead owner still cannot be promoted to framebufferOnly=1 writer.
        Log readLog;
        auto readDev = open(readLog, s, "ok");
        @autoreleasepool {
            auto rd = targetDescriptor(1272, 2772);
            rd.pixelFormat = MTLPixelFormatRGBA16Float;
            rd.usage = MTLTextureUsageShaderRead;
            auto ro = [readDev newTextureWithDescriptor:rd iosurface:s plane:0];
            CHECK(ro && readLog.imports == 1);
            rd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            [(id<SurfaceDisplayFramebuffer>)rd setFramebufferOnly:YES];
            CHECK(![readDev newTextureWithDescriptor:rd iosurface:s plane:0]);
        }
        CHECK(readLog.frees == 1 && !IOSurfaceGetUseCount(s) && !readDev.session->close());
        CFRelease(s2);
        CFRelease(s);
    }
    std::puts("PASS backboardd 1272x2772 RGhA 0x700 framebufferOnly=1->0 and same-ID IOSurfaceRef sharing");

    // 3c. Hot-path purgeable skip still detects volatile transition after seed change.
    {
        auto s = makeImage(w, h, stride, extent, 0, 0x42475241, false, false, 4, kIOSurfaceMapDefaultCache);
        CHECK(s);
        Log log;
        auto dev = open(log, s, "async");
        @autoreleasepool {
            auto d = targetDescriptor(w, h);
            d.usage |= MTLTextureUsageShaderRead;
            auto surface = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            auto tmp = [dev newTextureWithDescriptor:targetDescriptor(w, h)];
            auto q = [dev newCommandQueue];
            CHECK(surface && tmp && q);
            auto runCopy = [&](bool expectOK) {
                const auto prior = log.events.submissions;
                auto cmd = [q commandBuffer];
                auto enc = [cmd blitCommandEncoder];
                [enc copyFromTexture:surface toTexture:tmp];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(log.events.submissions == prior + unsigned(expectOK));
                CHECK(expectOK ? (cmd.status == MTLCommandBufferStatusCompleted && !cmd.error) :
                                 (cmd.status == MTLCommandBufferStatusError && cmd.error));
            };
            // First two submits succeed (first verifies purgeable, second hits hot-path cache).
            runCopy(true);
            runCopy(true);
            // Bump seed via Lock/Unlock and mark Volatile -> next submit MUST re-check and reject!
            CHECK(!IOSurfaceLock(s, 0, nullptr));
            CHECK(!IOSurfaceUnlock(s, 0, nullptr));
            uint32_t old = 0;
            CHECK(!IOSurfaceSetPurgeable(s, kIOSurfacePurgeableVolatile, &old));
            runCopy(false);
            // Restore NonVolatile -> recovers cleanly.
            CHECK(!IOSurfaceSetPurgeable(s, kIOSurfacePurgeableNonVolatile, &old));
            runCopy(true);
        }
        CHECK(!dev.session->close() && !IOSurfaceGetUseCount(s));
        CFRelease(s);
    }
    std::puts("PASS hot-path purgeable check skips redundant IPC and catches volatile after seed change");

    // 4. backboardd sampling wallpaper 1272x2772 BGRA usage=1 (ShaderRead) surfaceCache=0x700
    //    -> zero-copy NC-OSH (RequireUncached) + sampled draw retirement.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241, false, false, 4, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        Log log;
        auto dev = open(log, s, "wc-sample");
        @autoreleasepool {
            auto q = [dev newCommandQueue];
            NSError *error = nil;
            auto lib = [dev newLibraryWithFile:[dir stringByAppendingPathComponent:@"fragment.metallib"] error:&error];
            CHECK(lib && !error);
            auto rp = [MTLRenderPipelineDescriptor new];
            rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [dev newRenderPipelineStateWithDescriptor:rp
                                                  vertexFunction:[lib newFunctionWithName:@"canvas"]
                                                fragmentFunction:[lib newFunctionWithName:@"texelAtPixel"]
                                                           error:&error];
            CHECK(pso && !error);
            auto target = [dev newTextureWithDescriptor:targetDescriptor(64, 64)];
            auto d = targetDescriptor(1272, 2772);
            d.usage = MTLTextureUsageShaderRead;
            auto sampled = [dev newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(sampled && sampled.iosurface == s && sampled.usage == MTLTextureUsageShaderRead &&
                  sampled.cpuCacheMode == MTLCPUCacheModeWriteCombined && sampled.bytesPerRow == 5120 &&
                  log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);
            auto cmd = [q commandBuffer];
            auto pass = [xMetalRenderPassDescriptor new];
            pass.colorTexture = target;
            pass.loadAction = MTLLoadActionClear;
            pass.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            uint32_t mip = 0;
            [enc setRenderPipelineState:pso];
            [enc setFragmentTexture:sampled atIndex:0];
            [enc setFragmentBytes:&mip length:sizeof(mip) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit];
            log.wait(log.entered);
            CHECK(!log.frees && IOSurfaceGetUseCount(s) == 1);
            dispatch_semaphore_signal(log.leave);
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
        }
        CHECK(log.imports == 1 && log.maps == 1 && log.frees == 1 && log.inspections == 1);
        CHECK(!IOSurfaceGetUseCount(s) && !dev.session->close());
        CFRelease(s);
    }

    // 5. backboardd BGRA8 1272x2772 0x700 framebufferOnly=1 -> framebufferOnly=0 renderView alias sharing.
    {
        auto s = makeImage(1272, 2772, 5120, 14192640, 0, 0x42475241, false, false, 4, kIOMapRealTimeCache);
        CHECK(s && IOSurfaceGetCacheMode(s) == kIOMapRealTimeCache);
        Log log;
        auto dev = open(log, s, "ok");
        @autoreleasepool {
            auto fbDesc = targetDescriptor(1272, 2772);
            fbDesc.pixelFormat = MTLPixelFormatBGRA8Unorm;
            fbDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<SurfaceDisplayFramebuffer>)fbDesc setFramebufferOnly:YES];
            auto first = [dev newTextureWithDescriptor:fbDesc iosurface:s plane:0];
            CHECK(first && first.isFramebufferOnly && first.backing &&
                  first.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
                  log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);
            MTLTextureDescriptor *rwDesc = [fbDesc copy];
            [(id<SurfaceDisplayFramebuffer>)rwDesc setFramebufferOnly:NO];
            auto second = [dev newTextureWithDescriptor:rwDesc iosurface:s plane:0];
            CHECK(second && !second.isFramebufferOnly && second.backing == first.backing &&
                  log.imports == 1 && log.maps == 1 && IOSurfaceGetUseCount(s) == 1);
        }
        CHECK(log.imports == 1 && log.maps == 1 && log.frees == 1 && !IOSurfaceGetUseCount(s) && !dev.session->close());
        CFRelease(s);
    }
    std::puts("PASS zero-copy 0x700 NC-OSH: MercuryPoster BGRA_sRGB, backboardd RGhA/BGRA8, wallpaper BGRA ShaderRead + unaligned fallback");
}

} // namespace
int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 3);
        std::string mode = argv[2];
        if (mode == "staged-surface-reopen" || mode == "ok") {
            for (bool mask : {true, false})
                for (bool writableOwner : {false, true}) stagedSurfaceReopen(mask, writableOwner);
            if (mode == "staged-surface-reopen") return 0;
        }
        if (mode == "la08-sample") {
            stagedSource(48,96,128,72,MTLPixelFormatRG8Unorm);
            stagedSource(10,32,64,15,MTLPixelFormatRG8Unorm);
            stagedSource(34,80,128,49,MTLPixelFormatRG8Unorm);
            stagedSource(34,96,128,49,MTLPixelFormatRG8Unorm);
            stagedSource(84,176,192,42,MTLPixelFormatRG8Unorm);
            for (size_t row : {80u,82u,112u}) {
                auto mask=makeImage(34,49,row,row*49,0,0x4c413038,false,false,2);
                CHECK(mask);
                Log log;
                auto dev=open(log,mask,"staged-source");
                auto desc=targetDescriptor(34,49);
                desc.pixelFormat=MTLPixelFormatRG8Unorm;
                desc.usage=MTLTextureUsageShaderRead;
                if (row==80) desc.usage|=MTLTextureUsageRenderTarget;
                CHECK(![dev newTextureWithDescriptor:desc iosurface:mask plane:0]);
                CHECK(!dev.session->close() && !IOSurfaceGetUseCount(mask) && !log.imports);
                CFRelease(mask);
            }
            return 0;
        }
#if defined(XMETAL_FDL)
        if (mode == "ubwc-direct") {
            ubwcScanoutCompanion();
            return 0;
        }
#endif
        if (mode == "staged-publication-serial" || mode == "staged-publication-async") {
            const char *transport = mode == "staged-publication-serial" ? "staged" : "staged-async";
            for (bool seedTamper : {false, true})
                stagedBGRA(@(argv[1]), transport, 318, 693, 1280, 1280, seedTamper);
            std::printf("PASS staged publication %s reports known writeback failure, preserves scheduled FIFO and forwards only valid output\n",
                        transport);
            return 0;
        }
        const bool wc = mode.compare(0, 3, "wc-") == 0;
        auto s = makeImage(w,h,stride,extent,0,0x42475241,false,wc);
        CHECK(s);
        if (mode == "ok") {
#if defined(XMETAL_FDL)
            turnedFramebuffer(@(argv[1]));
            sharedSrgbCompute(@(argv[1]));
            colorImportLayouts(@(argv[1]));
            directPublication(@(argv[1]));
#endif
            displaySampling(@(argv[1]), false);
            displaySampling(@(argv[1]), true);
            feedbackSnapshots(@(argv[1]));
            submissionCollision(@(argv[1]),s);
            asyncResidency(@(argv[1]),s);
            texture_test::surfaces([](IOSurfaceRef surface, MTLTextureDescriptor *d) {
                Log log;
                auto dev=open(log,surface);
                @autoreleasepool {
                    if (d.pixelFormat==MTLPixelFormatBGR10A2Unorm) {
                        MTLTextureDescriptor *wrong=[d copy];
                        wrong.pixelFormat=MTLPixelFormatBGRA8Unorm;
                        CHECK(![dev newTextureWithDescriptor:wrong iosurface:surface plane:0]);
                        wrong.pixelFormat=d.pixelFormat;
                        wrong.usage=MTLTextureUsageUnknown;
                        CHECK(![dev newTextureWithDescriptor:wrong iosurface:surface plane:0]);
                        CHECK(!log.imports);
                    }
                    auto t=[dev newTextureWithDescriptor:d iosurface:surface plane:0];
                    CHECK(t && t.iosurface==surface && t.bytesPerRow==IOSurfaceGetBytesPerRow(surface));
                    texture_test::shared(t,d);
                }
                CHECK(!dev.session->close() && log.imports==1 && log.maps==1 && log.frees==1);
                CHECK(!IOSurfaceGetUseCount(surface));
            });
            cpuTransfers(s, false);
            receiptAfterCPU(@(argv[1]), s, false);
            receiptAfterCPU(@(argv[1]), s, true);
            negative(s);
            pooledSubDimensionViews();
            sharedBuffer(s);
            layerView(s);
            lifetime(s);
            concurrent(s);
        }
        if (mode == "wc-ok") rejectUnproven(s);
        if (mode == "wc-ok") cpuTransfers(s, true);
        if (mode == "wc-ok") halfFloatCompositor(@(argv[1]));
        if (mode == "ok" || mode == "wc-ok") {
            auto full = makeImage(1272,2772,5120,14192640,0,0x42475241,false,wc);
            CHECK(full);
            if (wc) compositor(@(argv[1]),full);
            exercise(@(argv[1]), full, mode);
            CFRelease(full);
            auto tenBit = makeImage(1272,2772,5120,14192640,0,0x6c313072,false,wc);
            CHECK(tenBit);
            if (wc) compositor(@(argv[1]),tenBit);
            exercise(@(argv[1]), tenBit, mode);
            CFRelease(tenBit);
        }
        exercise(@(argv[1]), s, mode);
        CFRelease(s);
        if (mode == "ok") {
            clippedIOSurfaceClear();
            stagedTenBit(@(argv[1]));
            stagedWriteCombined(@(argv[1]));
            boot143ZeroCopyAndAsyncPipelining(@(argv[1]));
            stagedMask(@(argv[1]));
            stagedSource(48,96,128,72,MTLPixelFormatRG8Unorm);
            iconSample(@(argv[1]));
#if defined(XMETAL_FDL)
            ubwcScanoutCompanion();
#endif
            zeroCopyRealTimeCache(@(argv[1]));
            stagedSource(765,6144,6144,300);
            stagedSource(747,6016,6016);
            stagedSource(792,6336,6400);
            stagedSource(1120,4608,4608,1152,MTLPixelFormatBGRA8Unorm);
            stagedSource(1100,4416,4416,619,MTLPixelFormatRGBA8Unorm);
            stagedSource(105,448,448,105,MTLPixelFormatBGR10A2Unorm);
            stagedSource(792,6336,6400,springHeight,MTLPixelFormatRGBA16Float,kIOMapRealTimeCache);
            stagedSource(130,1088,1152,64);
            stagedHalfFloat(@(argv[1]),"staged-async",792,6336,6400,springHeight,kIOMapRealTimeCache);
            stagedHalfFloat(@(argv[1]),"staged-async",130,1088,1152,64);
            stagedBGRA(@(argv[1]),"staged-server",1120,1152,4608,4608);
            stagedBGRA(@(argv[1]),"staged-server",1272,2772,5088,5120);
            // SpringBoard's actual icon export row pitches and CA capture.
            // Check the padded GPU copy and visible-only copyback independently.
            exportVMStates();
            wrappedExports(@(argv[1]));
            packedExports(@(argv[1]));
            stagedBGRA(@(argv[1]),"staged-server",204,204,816,832);
            stagedBGRA(@(argv[1]),"staged-async",204,204,816,832);
            stagedHalfFloat(@(argv[1]),"staged-async",204,1632,1664,204);
            stagedBGRA(@(argv[1]),"staged-server",72,52,288,320);
            stagedBGRA(@(argv[1]),"staged-server",38,38,160,192);
            for (const char *kind : {"staged","staged-async"}) {
                stagedHalfFloat(@(argv[1]),kind,762,6144,6144);
                stagedHalfFloat(@(argv[1]),kind,792,6336,6400);
                stagedBGRA(@(argv[1]),kind,318,693,1280,1280);
            }
            stagedBGRA(@(argv[1]),"staged-server",318,693,1280,1280,false,true);
            stagedBGRA(@(argv[1]),"staged-server",318,693,1280,1280,true,true);
            stagedBGRA(@(argv[1]),"staged-server",318,693,1272,1280,false,false);
            stagedBGRA(@(argv[1]),"staged-server",1272,156,5120,5120);
            stagedBGRA(@(argv[1]),"staged",318,693,1280,1280,true);
            stagedBGRA(@(argv[1]),"staged-async",318,693,1280,1280,true);
            stagedHalfFloat(@(argv[1]),"staged-timeout",792,6336,6400);
        }
        if (mode == "wc-ok") {
            // Verify unretained borrowed-resource invalidation reports "acquire", not "submit"/"retire", with 0 submissions.
            auto dummy = makeImage(w, h, stride, extent);
            CHECK(dummy);
            Log acquireLog;
            auto acquireDev = open(acquireLog, dummy, "ok");
            @autoreleasepool {
                auto q = [acquireDev newCommandQueue];
                auto cmd = [q commandBufferWithUnretainedReferences];
                auto dst = [acquireDev newBufferWithLength:256 options:0];
                @autoreleasepool {
                    auto gone = [acquireDev newBufferWithLength:256 options:0];
                    auto blit = [cmd blitCommandEncoder];
                    [blit copyFromBuffer:gone sourceOffset:0 toBuffer:dst destinationOffset:0 size:64];
                    [blit endEncoding];
                }
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error &&
                      !cmd.submittedFence && !acquireLog.events.submissions);
                CHECK(cmd.failureStage && !std::strcmp(cmd.failureStage, "acquire"));
            }
            CHECK(!acquireDev.session->close());
            CFRelease(dummy);
            std::puts("PASS unretained borrowed-resource failure attributed to acquire (not submit/retire), 0 submissions");
            stagedBGRA(@(argv[1]),"staged-server-timeout",318,693,1280,1280,false,true);
        }
        std::printf("PASS system surface %s\n", mode.c_str());
    }
    return 0;
}
