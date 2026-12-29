// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#include "../NativeAdrenoFlexABI.hpp"
#import <Metal/Metal.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_statistics.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
#else
#import "../xMetalIOSurface.h"
#import "../RecordedWork.hpp"
#include "../NativeInline.hpp"
#import "HostChannel.hpp"
#import "system_surface_fixture.hpp"
#include <fcntl.h>
#if defined(XMETAL_FDL)
#include "A840Texture.hpp"
#include "NativeTextureFormat.hpp"
#endif
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalCommandBuffer (NoCopyTest)
- (BOOL)commitAndWaitUntilSubmitted;
@end
@interface xMetalDevice (NoCopyTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (Session *)session;
@end
@interface xMetalTexture (NoCopyTest)
- (std::shared_ptr<Buffer>)pinBacking;
@end
@interface xMetalBuffer (NoCopyTest)
- (std::shared_ptr<Buffer>)pinBacking;
@end
#endif

namespace {
const size_t page = size_t(getpagesize());
void wait(dispatch_semaphore_t s)
{
    CHECK(!dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
}

struct Pages {
    size_t bytes;
    uint8_t *base;
    std::atomic<unsigned> returned{0};
    dispatch_semaphore_t receipt = dispatch_semaphore_create(0);
    explicit Pages(size_t n, int tag = -1) : bytes(n * page), base(static_cast<uint8_t *>(mmap(
        nullptr, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, tag, 0)))
    {
        CHECK(base != MAP_FAILED && !(uintptr_t(base) % page));
    }
    ~Pages() { CHECK(!munmap(base, bytes)); }
    void finish(void *p, size_t n)
    {
        CHECK(p == base && n == bytes && returned.fetch_add(1) == 0);
        dispatch_semaphore_signal(receipt);
    }
    void verify() { wait(receipt); CHECK(returned.load() == 1); }
};

#if !defined(XMETAL_APPLE_REFERENCE)
struct Stats {
    Events events;
    std::atomic<unsigned> imports{0}, mapped{0}, uncachedMapped{0}, freed{0};
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
};

struct Transport final : Channel {
    std::shared_ptr<Stats> owner;
    Stats &stats;
    HostChannel host;
    const std::string mode;
    struct Import { uint64_t base, size, gpu; };
    std::map<uint64_t, Import> imports;
    explicit Transport(std::shared_ptr<Stats> s, const std::string &m)
        : owner(std::move(s)), stats(*owner), host(stats.events), mode(m)
    {
        host.params.flags |= NativeAdrenoParamsImportRwCoherent;
        if (mode == "missing") host.params.flags &= ~NativeAdrenoParamsHostImport;
        if (mode == "role" || mode == "role-block" || mode == "role-timeout" ||
            mode == "role-fault" || mode == "role-qc" || mode == "role-async" ||
            mode == "role-async-block" || mode == "role-uncached")
            host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        if (mode == "role-qc" || mode == "qc") {
            host.params.max_bo_bytes = 16 << 20;
            host.device.va_size = 16 << 20;
        }
    }
    bool concurrentWait() const override {
#if defined(XMETAL_TEST_TIMELINE)
        return true;
#else
        return mode == "role-async" || mode == "role-async-block";
#endif
    }
    uint64_t registryID() const override { return host.registryID(); }
    void *nextMapAddress = nullptr;
    bool refusedTail = false;
    std::map<uint32_t, void *> injectedMaps;
    IOReturn map(uint32_t t, void **a, uint64_t *n) override
    {
        auto status = host.map(t, a, n);
        if (!status && mode=="dirty-stage") std::memset(*a,0xa5,*n);
        if (!status && nextMapAddress) {
            *a = nextMapAddress;
            injectedMaps[t] = nextMapAddress;
            nextMapAddress = nullptr;
        }
        return status;
    }
    IOReturn unmap(uint32_t t, void *a) override
    {
        auto it = injectedMaps.find(t);
        if (it != injectedMaps.end() && it->second == a) {
            injectedMaps.erase(it);
            return host.unmap(t, host.bo(t).data);
        }
        return host.unmap(t, a);
    }
    IOReturn close() override { return host.close(); }
    void *translate(uint64_t va, size_t bytes, bool readOnly = false)
    {
        for (auto &[handle, b] : imports) {
            if (!b.gpu || va < b.gpu || va - b.gpu >= b.size) continue;
            CHECK(bytes <= b.size - (va - b.gpu));
            return reinterpret_cast<void *>(b.base + (va - b.gpu));
        }
        return host.translate(va, bytes, readOnly ? 1 : 3);
    }
    IOReturn call(uint32_t kind, const void *in, size_t n, void *out, size_t bytes) override
    {
        auto read = [&](auto &v) { CHECK(in && n == sizeof(v)); std::memcpy(&v, in, n); };
        auto send = [&](auto v) { CHECK(out && bytes == sizeof(v)); std::memcpy(out, &v, bytes); };
        if (kind==NativeAdrenoMethodBoAlloc && mode=="no-tail") {
            NativeAdrenoAbiBoAlloc v{}; read(v);
            if (v.bytes>16384) {
                CHECK(!refusedTail);
                refusedTail=true;
                return kIOReturnNoSpace;
            }
        }
        if (kind == NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport v{}; read(v);
            CHECK(v.address && !(v.address % page) && v.bytes && !(v.bytes % page));
            const auto handle = UINT64_C(0x100000000) + ++stats.imports;
            if (mode == "deny") return kIOReturnNotPermitted;
            imports.emplace(handle, Import{v.address, v.bytes, 0});
            if (mode == "lost") return kIOReturnIOError;
            send(NativeAdrenoAbiBoAllocReply{mode == "zero" ? 0 : handle});
            return mode == "partial" ? kIOReturnBadArgument : kIOReturnSuccess;
        }
        if (kind == NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap v{}; read(v);
            if (imports.count(v.handle)) {
                auto &binding = imports.at(v.handle);
                CHECK(!binding.gpu && v.iova && !(v.iova & 4095) && v.permissions == 3);
                if (v.reserved == xmetal::driver::abi::MapRequireWritableCoherentImport) {
                    CHECK(v.writeback == 1 && v.shareability == 3);
                    ++stats.mapped;
                    if (mode == "uncached") return kIOReturnBadArgument;
                    if (mode == "readonly" || mode == "map-free") return kIOReturnUnsupported;
                    binding.gpu = v.iova;
                    send(NativeAdrenoAbiBoMapReply{v.iova + (mode == "wrong-va" ? 4096 : 0)});
                    return kIOReturnSuccess;
                }
                if (v.reserved == NativeAdrenoMapFlagRequireUncached) {
                    CHECK(v.writeback == 0 && v.shareability == 2);
                    ++stats.uncachedMapped;
                    if (mode != "uncached" && mode != "role-uncached") return kIOReturnUnsupported;
                    binding.gpu = v.iova;
                    send(NativeAdrenoAbiBoMapReply{v.iova});
                    return kIOReturnSuccess;
                }
                CHECK(false);
            }
        }
        if (kind == NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree v{}; read(v);
            if (imports.count(v.handle)) {
                CHECK(!host.busy && !bytes);
                if (mode == "free" || mode == "map-free") return kIOReturnIOError;
                imports.erase(v.handle);
                ++stats.freed;
                return kIOReturnSuccess;
            }
        }
        if (kind == NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence waitFor{}; read(waitFor);
            CHECK(host.busy && waitFor.fence == stats.events.submissions && !bytes);
            if (mode == "block" || mode == "role-block" || mode == "role-async-block") {
                dispatch_semaphore_signal(stats.entered); wait(stats.release);
            }
            if (mode == "timeout") return kIOReturnTimeout;
            // Decode the real CP_MEMCPY packet at retirement in the host
            // test transport. No driver fallback and no A840 execution.
            const auto &ib = host.ib;
            CHECK(ib.iova == host.bo(ib.handle).va && ib.bytes && !(ib.bytes % 28));
            auto *p = reinterpret_cast<uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            for (size_t i = 0; i < ib.bytes / 28; ++i, p += 7) {
                CHECK(p[0] == 0x70758005 && p[1] && p[1] <= 1024 && p[6] == 0x70928000);
                const uint64_t src = p[2] | (uint64_t(p[3]) << 32);
                const uint64_t dst = p[4] | (uint64_t(p[5]) << 32);
                const size_t size = size_t(p[1]) * sizeof(uint32_t);
                std::memcpy(translate(dst, size), translate(src, size, mode == "graph-file"), size);
            }
            if (mode == "role-timeout") return kIOReturnTimeout;
            ++stats.events.waits;
            host.busy = false;
            host.faults += (mode == "fault" || mode == "role-fault");
            return kIOReturnSuccess;
        }
        return host.call(kind, in, n, out, bytes);
    }
};

xMetalDevice *open(const std::shared_ptr<Stats> &stats, const std::string &mode = "",
                   Transport **transportOut = nullptr)
{
    auto channel = std::make_unique<Transport>(stats, mode);
    if (transportOut) *transportOut = channel.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel), session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}
#if defined(XMETAL_FDL)
void shareTexture()
{
    auto stats=std::make_shared<Stats>();
    id<MTLDevice> device=(id)open(stats);
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                             width:61 height:64 mipmapped:NO];
    d.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
    d.storageMode=MTLStorageModeShared;
    @autoreleasepool {
        CHECK(![[device newTextureWithDescriptor:d] newSharedTextureHandle]);
        id<MTLTexture> t=[device newSharedTextureWithDescriptor:d];
        CHECK(t.isShareable && t.iosurface && t.width==61 && t.height==64 && stats->imports==1);
        t.label=@"original";
        auto h=[t newSharedTextureHandle];
        t.label=@"changed";
        CHECK(h.device==device && [h.label isEqual:@"original"]);
        id<MTLDevice> other=(id)open(std::make_shared<Stats>());
        CHECK(![other newSharedTextureWithHandle:h]);
        auto alias=[device newSharedTextureWithHandle:h];
        CHECK(alias.isShareable && t!=alias && alias.iosurface==t.iosurface && [alias.label isEqual:h.label]);
        auto region=MTLRegionMake2D(60,63,1,1);
        uint32_t pixel=0xaabbccdd, result=0;
        [t replaceRegion:region mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
        t=nil;
        h=nil;
        [alias getBytes:&result bytesPerRow:4 fromRegion:region mipmapLevel:0];
        CHECK(pixel==result && stats->imports==1 && !stats->freed);
        d.height=63;
        CHECK(![device newSharedTextureWithDescriptor:d]);
        d.height=64;
        d.storageMode=MTLStorageModePrivate;
        CHECK(![device newSharedTextureWithDescriptor:d]);
    }
    CHECK(stats->freed==1);
    puts("PASS shared texture handle, IOSurface alias, lifetime and device identity");
}
#endif
#endif

void transfer(bool borrowed)
{
    auto source = std::make_shared<Pages>(2), dest = std::make_shared<Pages>(2);
    std::vector<uint8_t> expected(dest->bytes, 0xa7);
    std::memset(dest->base, 0xa7, dest->bytes);
#if !defined(XMETAL_APPLE_REFERENCE)
    auto counters = std::make_shared<Stats>();
    auto &s = *counters;
#endif
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto d = MTLCreateSystemDefaultDevice();
#else
        auto d = open(counters, "block");
#endif
        auto queue = [d newCommandQueue];
        auto cmd = borrowed ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        CHECK(cmd && bool(cmd.retainedReferences) != borrowed);
        @autoreleasepool {
            auto src = [d newBufferWithBytesNoCopy:source->base length:source->bytes
                options:MTLResourceStorageModeShared deallocator:^(void *p, NSUInteger n) { source->finish(p, n); }];
            auto dst = [d newBufferWithBytesNoCopy:dest->base length:dest->bytes
                options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked
                deallocator:^(void *p, NSUInteger n) { dest->finish(p, n); }];
            CHECK(src && dst && src.contents == source->base && dst.contents == dest->base &&
                  src.device == d && dst.device == d && src.length == source->bytes && dst.length == dest->bytes);
            CHECK(src.storageMode == MTLStorageModeShared && dst.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
                  dst.hazardTrackingMode == MTLHazardTrackingModeTracked && src.gpuAddress != dst.gpuAddress);
#if !defined(XMETAL_APPLE_REFERENCE)
            CHECK(s.imports == 2 && s.mapped == 2 && !s.events.allocations &&
                  d.currentAllocatedSize == source->bytes + dest->bytes);
#endif
            for (size_t i = 0; i < source->bytes; ++i) source->base[i] = uint8_t(i * 47 + (i >> 7) + 1);
            const size_t from = page - 16, to = 56, size = page + 4;
            std::memcpy(expected.data() + to, source->base + from, size);
            auto encoder = [cmd blitCommandEncoder];
            [encoder copyFromBuffer:src sourceOffset:from toBuffer:dst destinationOffset:to size:size];
            [encoder endEncoding];
            [cmd commit];
#if defined(XMETAL_APPLE_REFERENCE)
            // An unretained Metal command requires the app to keep its
            // resources alive until completion.
            [cmd waitUntilCompleted];
            CHECK(src && dst);
#else
            wait(s.entered);
            // The xMetal worker has acquired the native backing store. Drop
            // wrappers while the transport still owns an unretired command.
            CHECK(src && dst && !s.freed);
#endif
        }
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK(!s.freed && !source->returned && !dest->returned);
        dispatch_semaphore_signal(s.release);
        [cmd waitUntilCompleted];
#endif
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
    }
    source->verify();
    dest->verify();
    CHECK(!std::memcmp(expected.data(), dest->base, dest->bytes));
    for (size_t i = 0; i < source->bytes; ++i) CHECK(source->base[i] == uint8_t(i * 47 + (i >> 7) + 1));
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(s.freed == 2 && s.events.submissions == 1 && s.events.waits == 1);
#endif
}

#if !defined(XMETAL_APPLE_REFERENCE)
void graphOwnedConstantImport()
{
    constexpr MTLResourceOptions hint = 1UL << 20;
    auto stats = std::make_shared<Stats>();
    auto d = open(stats);
    for (size_t length : {size_t(256), size_t(4608), page}) @autoreleasepool {
        std::vector<uint8_t> data(length, 0x5a);
        auto owner = length == page ? [d newBufferWithBytes:data.data() length:length options:0]
                                    : [d newBufferWithLength:length options:0];
        auto *bytes = static_cast<uint8_t *>(owner.contents);
        CHECK(owner && bytes);
        CHECK(![d newBufferWithBytesNoCopy:bytes length:length options:0 deallocator:nil]);
        CHECK(![d newBufferWithBytesNoCopy:bytes length:length-4 options:hint deallocator:nil]);
        CHECK(![d newBufferWithBytesNoCopy:bytes+4 length:length-4 options:hint deallocator:nil]);
        CHECK(![d newBufferWithBytesNoCopy:bytes length:length+4 options:hint deallocator:nil]);
        CHECK(![d newBufferWithBytesNoCopy:bytes length:length options:hint
                                deallocator:^(void *, NSUInteger) { std::abort(); }]);
        const auto live = d.currentAllocatedSize;
        auto alias = [d newBufferWithBytesNoCopy:bytes length:length options:hint deallocator:nil];
        CHECK(alias && alias != owner && alias.device == d && alias.contents == bytes && alias.length == length);
        CHECK(alias.resourceOptions == MTLResourceHazardTrackingModeTracked && alias.unfilteredResourceOptions == hint);
        CHECK([alias pinBacking] == [owner pinBacking] && d.currentAllocatedSize == live);
        owner = nil;
        auto again = [d newBufferWithBytesNoCopy:bytes length:length options:hint deallocator:nil];
        CHECK(again && again != alias && [again pinBacking] == [alias pinBacking]);
        alias = nil;
        // A snapshot would miss changes made through the caller after wrapping.
        for (size_t i=0; i<length; ++i) data[i] = bytes[i] = uint8_t(19*i+7);
        auto dst = [d newBufferWithLength:length options:0];
        auto cmd = [[d newCommandQueue] commandBuffer];
        auto enc = [cmd blitCommandEncoder];
        [enc copyFromBuffer:again sourceOffset:0 toBuffer:dst destinationOffset:0 size:length];
        [enc endEncoding];
        again = nil;
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        CHECK(!std::memcmp(dst.contents, data.data(), length));
    }
    CHECK(!stats->imports && stats->events.submissions == 3 && stats->events.waits == 3);
    puts("PASS graph exact shared owner aliases, retained backing, checked extent and ownership");
}


void graphFileConstantImport()
{
    constexpr MTLResourceOptions hint = 1UL << 20;
    const char *tmp = std::getenv("TMPDIR");
    std::string path = std::string(tmp ? tmp : "/tmp") + "/xmetal-graph-XXXXXX";
    const int fd = mkstemp(path.data());
    CHECK(fd >= 0);
    const int ro = ::open(path.data(), O_RDONLY);
    CHECK(ro >= 0 && !unlink(path.data()));
    std::vector<uint8_t> data(page*2);
    for (size_t i=0; i<data.size(); ++i) data[i] = uint8_t(i*23+3);
    CHECK(write(fd,data.data(),data.size()) == ssize_t(data.size()));
    auto stats = std::make_shared<Stats>();
    auto d = open(stats,"graph-file");
    auto map = [&](int descriptor) {
        auto *p = static_cast<uint8_t *>(mmap(nullptr,data.size(),PROT_READ,MAP_SHARED,descriptor,0));
        CHECK(p != MAP_FAILED);
        return p;
    };
    // O_RDWR can be promoted to a writable file mapping. The hint never
    // grants this mapping a new type of access.
    auto *rw = map(fd);
    CHECK(![d newBufferWithBytesNoCopy:rw length:64 options:hint deallocator:nil]);
    CHECK(!munmap(rw,data.size()));
    // MPSGraph also allocates a writable arena. Hold six 252-byte
    // constants at successive 256-byte offsets within one OS page.
    {
        auto *arena = static_cast<uint8_t *>(mmap(nullptr,data.size(),PROT_READ|PROT_WRITE,MAP_SHARED,fd,0));
        CHECK(arena != MAP_FAILED);
        auto counters = std::make_shared<Stats>();
        @autoreleasepool {
            auto device = open(counters);
            auto queue = [device newCommandQueue];
            CHECK(![device newBufferWithBytesNoCopy:arena length:252 options:0 deallocator:nil]);
            xMetalBuffer *slices[6]{};
            for (unsigned i=0; i<6; ++i) {
                auto *ptr = arena+256*i;
                slices[i] = [device newBufferWithBytesNoCopy:ptr length:252 options:hint deallocator:nil];
                CHECK(slices[i] && slices[i].device == device && slices[i].length == 252 &&
                      slices[i].contents == ptr);
                data[256*i+3] = ptr[3] = uint8_t(70+i);
            }
            auto dst = [device newBufferWithLength:256*6 options:0];
            auto batch = [&](bool write) {
                auto cmd = [queue commandBuffer];
                auto enc = [cmd blitCommandEncoder];
                for (unsigned i=0; i<6; ++i) {
                    if (write) [enc copyFromBuffer:dst sourceOffset:256*i toBuffer:slices[i] destinationOffset:0 size:252];
                    else [enc copyFromBuffer:slices[i] sourceOffset:0 toBuffer:dst destinationOffset:256*i size:252];
                }
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            };
            batch(false);
            for (unsigned i=0; i<6; ++i) {
                auto *got = static_cast<uint8_t *>(dst.contents)+i*256;
                CHECK(!std::memcmp(got,data.data()+i*256,252));
                data[256*i+251] = got[251] = uint8_t(80+i);
            }
            batch(true);
            CHECK(!std::memcmp(data.data(),arena,data.size()));
            std::vector<uint8_t> disk(data.size());
            CHECK(pread(fd,disk.data(),disk.size(),0) == ssize_t(data.size()) && disk == data);
            CHECK(!counters->imports);
        }
        CHECK(!munmap(arena,data.size()));
    }
    auto *p = map(ro);
    CHECK(![d newBufferWithBytesNoCopy:p length:64 options:0 deallocator:nil]);
    CHECK(![d newBufferWithBytesNoCopy:p length:64 options:hint
                              deallocator:^(void *,NSUInteger){std::abort();}]);
    for (size_t n : {size_t(4), size_t(64), size_t(4608), page}) @autoreleasepool {
        const size_t off = n == 4608 ? 256 : 0;
        auto src = [d newBufferWithBytesNoCopy:p+off length:n options:hint deallocator:nil];
        CHECK(src && src.device == d && src.contents == p+off && src.length == n);
        CHECK(src.resourceOptions == MTLResourceHazardTrackingModeTracked && src.unfilteredResourceOptions == hint);
        auto dst = [d newBufferWithLength:n options:0];
        auto queue = [d newCommandQueue];
        CHECK(queue && dst);
        auto copy = [&](xMetalBuffer *from, xMetalBuffer *to) {
            auto cmd = [queue commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:from sourceOffset:0 toBuffer:to destinationOffset:0 size:n];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            return cmd.status;
        };
        CHECK(copy(src,dst) == MTLCommandBufferStatusCompleted);
        CHECK(!std::memcmp(dst.contents,data.data()+off,n));
        CHECK(copy(dst,src) == MTLCommandBufferStatusError);
        // The live source must be re-read on the next GPU submission.
        data[off] ^= 0xa5;
        CHECK(pwrite(fd,data.data()+off,1,off) == 1);
        CHECK(copy(src,dst) == MTLCommandBufferStatusCompleted);
        CHECK(!std::memcmp(dst.contents,data.data()+off,n));
    }
    CHECK(!stats->imports && stats->events.submissions == 8 && stats->events.waits == 8);
    CHECK(!mprotect(p+page,page,PROT_NONE));
    CHECK(![d newBufferWithBytesNoCopy:p+page-4 length:8 options:hint deallocator:nil]);
    CHECK(![d newBufferWithBytesNoCopy:p+page length:4 options:hint deallocator:nil]);
    CHECK(!munmap(p,data.size()));
    CHECK(!close(ro) && !close(fd));
    puts("PASS graph mapped file constants, packed RW arena, GPU read-only staging, live refresh, bounds and permissions");
}

void graphConstantImport()
{
    constexpr MTLResourceOptions hint = 1UL << 20;
    const auto stats = std::make_shared<Stats>();
    auto d = open(stats);
    Pages pages(2);
    for (size_t i = 0; i < page; ++i) pages.base[i] = uint8_t(i * 23 + 1);
    // The graph asks for the buffer's device before initializing its NDArray.
    // Exercise both a whole page and a read-only, non-page-aligned constant.
    for (bool partial : {false, true}) @autoreleasepool {
        auto *bytes = pages.base + (partial ? 256 : 0);
        const size_t length = partial ? 4608 : page;
        if (partial) CHECK(!mprotect(pages.base, pages.bytes, PROT_READ));
        auto src = [d newBufferWithBytesNoCopy:bytes length:length options:hint deallocator:nil];
        CHECK(src && src.device == d && src.contents == bytes && src.length == length);
        CHECK(src.resourceOptions == MTLResourceHazardTrackingModeTracked &&
              src.unfilteredResourceOptions == hint);
        auto dst = [d newBufferWithLength:length options:0];
        auto cmd = [[d newCommandQueue] commandBuffer];
        auto enc = [cmd blitCommandEncoder];
        [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:length];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        CHECK(!std::memcmp(dst.contents, bytes, length));
    }
    CHECK(stats->events.submissions == 2 && stats->events.waits == 2);
}

void rejection()
{
    auto s = std::make_shared<Stats>();
    auto observer = std::make_shared<Stats>();
    auto d = open(s), other = open(observer);
    auto m = std::make_shared<Pages>(4);
    auto rejected = [&](void *p, size_t n, MTLResourceOptions options = MTLResourceStorageModeShared) {
        CHECK(![d newBufferWithBytesNoCopy:p length:n options:options
            deallocator:^(void *, NSUInteger) { std::abort(); }]);
    };
    rejected(nullptr, page);
    rejected(m->base, 0);
    rejected(m->base, d.maxBufferLength + page);
    rejected(reinterpret_cast<void *>(UINTPTR_MAX - page + 1), page);
    rejected(m->base, page, MTLResourceStorageModePrivate);
    rejected(m->base, page, MTLResourceStorageModeMemoryless);
    constexpr MTLResourceOptions hint = 1UL << 20;
    rejected(m->base, page, hint | MTLResourceStorageModePrivate);
    rejected(m->base, page, hint | MTLResourceHazardTrackingModeMask);
    rejected(m->base, page, hint | (1UL << 21));
    auto none = std::make_shared<Pages>(1);
    CHECK(!mprotect(none->base, none->bytes, PROT_NONE));
    rejected(none->base, none->bytes);
    rejected(none->base, none->bytes, hint);
    void *unmapped = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(unmapped != MAP_FAILED && !munmap(unmapped, page));
    rejected(unmapped, page);
    auto owned = [d newBufferWithLength:3*page options:0];
    const uintptr_t landing = (uintptr_t(owned.contents) + page - 1) & ~(page - 1);
    rejected(reinterpret_cast<void *>(landing), page);
    CHECK(!s->imports && owned.contents);
    @autoreleasepool {
        auto b = [d newBufferWithBytesNoCopy:m->base + page length:2*page options:0 deallocator:nil];
        CHECK(b && b.contents == m->base + page && b.length == 2*page && b.allocatedSize == b.length);
        // Cross-device overlaps remain strictly rejected; disjoint ranges coexist.
        CHECK(![other newBufferWithBytesNoCopy:m->base length:2*page options:0 deallocator:nil]);
        CHECK(![other newBufferWithBytesNoCopy:m->base + 2*page length:2*page options:0 deallocator:nil]);
        CHECK(![other newBufferWithBytesNoCopy:m->base + page length:2*page options:0 deallocator:nil]);
        CHECK(![other newBufferWithBytesNoCopy:m->base length:4*page options:0 deallocator:nil]);
        auto before = [d newBufferWithBytesNoCopy:m->base length:page options:0 deallocator:nil];
        auto after = [other newBufferWithBytesNoCopy:m->base + 3*page length:page options:0 deallocator:nil];
        CHECK(before && after && s->imports == 2 && observer->imports == 1);
        auto td = targetDescriptor(16, 16);
        td.usage = MTLTextureUsageUnknown;
        CHECK(![b newTextureWithDescriptor:td offset:0 bytesPerRow:64]);
        CHECK(before.length == page && after.length == page);
    }
    CHECK(s->freed == 2 && observer->freed == 1);
    // A live IOSurface claim cannot be imported as an unguarded buffer.
    IOSurfaceRef surface = makeImage(64, 64, 256, 16384);
    CHECK(surface && !(uintptr_t(IOSurfaceGetBaseAddress(surface)) % page));
    @autoreleasepool {
        auto target = [d newTextureWithDescriptor:targetDescriptor(64, 64) iosurface:surface plane:0];
        CHECK(target && target.iosurface == surface);
        rejected(IOSurfaceGetBaseAddress(surface), IOSurfaceGetAllocSize(surface));
        CHECK(s->imports == 3 && target.iosurface == surface);
    }
    CHECK(!IOSurfaceGetUseCount(surface) && s->freed == 3);
    CFRelease(surface);
}

#if defined(XMETAL_FDL)
// A 64-byte aligned caller span, canaries on both sides where alignment
// permits, then a guard page. Deallocation must name only the exact payload.
struct PackedHost {
    Pages storage;
    const size_t bytes;
    uint8_t *const end;
    uint8_t *const base;
    std::atomic<unsigned> returned{0};
    explicit PackedHost(size_t n) : storage((n+page-1)/page+2), bytes(n),
        end(storage.base+storage.bytes-page), base(end-((n+63)&~size_t(63)))
    {
        CHECK(!mprotect(end,page,PROT_NONE));
        std::memset(storage.base,0x93,end-storage.base);
    }
    void finish(void *p, size_t n)
    {
        CHECK(p == base && n == bytes && returned.fetch_add(1) == 0);
        storage.finish(storage.base,storage.bytes);
    }
    void verify()
    {
        storage.verify();
        CHECK(returned == 1 && base[-1] == 0x93 &&
              std::all_of(base+bytes,end,[](uint8_t v) { return v == 0x93; }));
    }
};

// A self-contained block producer and a no-copy consumer. This exercises
// the layout boundary, without an image codec or an application cache.
void textureLayout()
{
    auto stats = std::make_shared<Stats>();
    auto device = open(stats, "qc");
    CHECK([device respondsToSelector:@selector(newTextureLayoutWithDescriptor:isHeapOrBufferBacked:)]);
    auto layoutFor = [&](MTLTextureDescriptor *td) {
        return [device newTextureLayoutWithDescriptor:td isHeapOrBufferBacked:NO];
    };
    auto descriptor = targetDescriptor(65, 35);
    descriptor.usage = MTLTextureUsageShaderRead;
    descriptor.pixelFormat = MTLPixelFormatASTC_4x4_LDR;
    CHECK(![device newTextureLayoutWithDescriptor:descriptor isHeapOrBufferBacked:YES]);
    auto reject = [&](auto change) {
        MTLTextureDescriptor *td = [descriptor copy];
        change(td);
        CHECK(!layoutFor(td));
    };
    for (auto f : {MTLPixelFormatInvalid, MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB,
                   MTLPixelFormatASTC_4x4_HDR, MTLPixelFormatASTC_12x12_HDR, MTLPixelFormat(191),
                   MTLPixelFormat(209)})
        reject([&](auto *td) { td.pixelFormat = f; });
    for (NSUInteger n : {NSUInteger(0), NSUInteger(16385), NSUIntegerMax}) {
        reject([&](auto *td) { td.width = n; });
        reject([&](auto *td) { td.height = n; });
    }
    reject([](auto *td) { td.textureType = MTLTextureType2DArray; });
    reject([](auto *td) { td.arrayLength = 2; });
    reject([](auto *td) { td.width = 16384; td.height = 16384; });
    reject([](auto *td) { td.depth = 2; });
    reject([](auto *td) { td.sampleCount = 2; });
    reject([](auto *td) { td.mipmapLevelCount = 2; });
    reject([](auto *td) { td.usage = MTLTextureUsageRenderTarget; });
    reject([](auto *td) { td.storageMode = MTLStorageModePrivate; });
    reject([](auto *td) { td.cpuCacheMode = MTLCPUCacheModeWriteCombined; });
    {
        MTLTextureDescriptor *swTd = [descriptor copy];
        swTd.swizzle = MTLTextureSwizzleChannelsMake(
            MTLTextureSwizzleZero, MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleOne);
        CHECK(layoutFor(swTd) != nil);
    }
    reject([](auto *td) { td.swizzle = MTLTextureSwizzleChannelsMake(
        MTLTextureSwizzle(0xff), MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleAlpha); });

    auto bad = [](auto attempt) {
        @try { attempt(); CHECK(false); }
        @catch (NSException *e) { CHECK([e.name isEqualToString:NSInvalidArgumentException]); }
    };
    auto l = layoutFor(descriptor);
    CHECK(l && l.size == 272*9 && l.alignment == 64);
    Pages a(1), b(1);
    std::memset(a.base, 0xaa, a.bytes);
    std::memset(b.base, 0xbb, b.bytes);
    auto full = MTLRegionMake2D(0, 0, 65, 35);
    auto invalid = [&](MTLRegion r, NSUInteger row, NSUInteger image, NSUInteger off, NSUInteger sl, NSUInteger lv) {
        bad([&] { [l copyFromLinearBytes:b.base linearOffset:off linearBytesPerRow:row linearBytesPerImage:image
                         toTextureMemory:a.base textureSlice:sl textureLevel:lv textureRegion:r]; });
        bad([&] { [l copyFromTextureMemory:a.base textureSlice:sl textureLevel:lv textureRegion:r
                             toLinearBytes:b.base linearOffset:off linearBytesPerRow:row linearBytesPerImage:image]; });
    };
    invalid(full,272,0,0,1,0);
    invalid(full,272,0,0,0,1);
    invalid(full,272,0,NSUIntegerMax,0,0);
    invalid(full,NSUIntegerMax-15,0,0,0,0);
    invalid(full,256,0,0,0,0);
    invalid(full,273,0,0,0,0);
    invalid(full,272,272*9-16,0,0,0);
    invalid(full,272,272*9+1,0,0,0);
    invalid(full,272,NSUIntegerMax-15,0,0,0);
    for (auto r : {MTLRegionMake2D(0,0,0,4), MTLRegionMake2D(1,0,4,4),
                   MTLRegionMake2D(0,1,4,4), MTLRegionMake2D(0,0,3,4),
                   MTLRegionMake2D(0,0,4,3), MTLRegionMake2D(64,32,2,3),
                   MTLRegionMake2D(64,32,1,NSUIntegerMax), MTLRegionMake2D(NSUIntegerMax,0,4,4),
                   MTLRegionMake3D(0,0,1,4,4,1), MTLRegionMake3D(0,0,0,4,4,2)})
        invalid(r,272,0,0,0,0);
    bad([&] { [l copyFromLinearBytes:a.base linearOffset:16 linearBytesPerRow:272 linearBytesPerImage:0
                     toTextureMemory:a.base textureSlice:0 textureLevel:0 textureRegion:full]; });
    mach_vm_address_t mirror = 0;
    vm_prot_t current = 0, maximum = 0;
    CHECK(mach_vm_remap(mach_task_self(), &mirror, a.bytes, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                        uintptr_t(a.base), FALSE, &current, &maximum, VM_INHERIT_NONE) == KERN_SUCCESS);
    CHECK(mirror && mirror != uintptr_t(a.base));
    bad([&] { [l copyFromLinearBytes:reinterpret_cast<void *>(mirror) linearOffset:0
                   linearBytesPerRow:272 linearBytesPerImage:0 toTextureMemory:a.base
                        textureSlice:0 textureLevel:0 textureRegion:full]; });
    CHECK(mach_vm_deallocate(mach_task_self(),mirror,a.bytes) == KERN_SUCCESS);
    CHECK(!mprotect(b.base,b.bytes,PROT_READ));
    bad([&] { [l initializeTextureMemory:b.base]; });
    bad([&] { [l copyFromTextureMemory:a.base textureSlice:0 textureLevel:0 textureRegion:full
                         toLinearBytes:b.base linearOffset:0 linearBytesPerRow:272 linearBytesPerImage:0]; });
    CHECK(!mprotect(b.base,b.bytes,PROT_NONE));
    invalid(full,272,0,0,0,0);
    CHECK(!mprotect(b.base,b.bytes,PROT_READ | PROT_WRITE));
    CHECK(std::all_of(a.base,a.base+a.bytes,[](uint8_t v) { return v == 0xaa; }));
    CHECK(std::all_of(b.base,b.base+b.bytes,[](uint8_t v) { return v == 0xbb; }));

    // A transfer missing the last byte must reject before changing row 0.
    Pages guarded(2);
    CHECK(!mprotect(guarded.base+page,page,PROT_NONE));
    bad([&] { [l copyFromLinearBytes:guarded.base linearOffset:page-272*9+1
                   linearBytesPerRow:272 linearBytesPerImage:0 toTextureMemory:a.base
                        textureSlice:0 textureLevel:0 textureRegion:full]; });
    CHECK(std::all_of(a.base,a.base+a.bytes,[](uint8_t v) { return v == 0xaa; }));
    [l copyFromLinearBytes:guarded.base linearOffset:page-272*9
         linearBytesPerRow:272 linearBytesPerImage:0 toTextureMemory:a.base
              textureSlice:0 textureLevel:0 textureRegion:full];
    CHECK(std::all_of(a.base,a.base+l.size,[](uint8_t v) { return !v; }) && a.base[l.size] == 0xaa);
    CHECK(![device newTextureWithBytesNoCopy:guarded.base+page-l.size+1 length:l.size
                                   descriptor:descriptor deallocator:nil]);

    // Layout readback may use a completed, read-only file. It grants no
    // write, GPU import, alias or live lease privileges.
    {
        const char *tmp = std::getenv("TMPDIR");
        std::string path = std::string(tmp ? tmp : "/tmp") + "/xmetal-layout-XXXXXX";
        const int fd = mkstemp(path.data());
        CHECK(fd >= 0);
        const int ro = ::open(path.data(), O_RDONLY);
        CHECK(ro >= 0 && !unlink(path.data()));
        std::vector<uint8_t> contents(page * 2);
        for (size_t i = 0; i < contents.size(); ++i) contents[i] = uint8_t(i * 17 + (i >> 8));
        CHECK(write(fd, contents.data(), contents.size()) == ssize_t(contents.size()));
        auto read = [&](const void *src, void *dst) {
            [l copyFromTextureMemory:src textureSlice:0 textureLevel:0 textureRegion:full
                       toLinearBytes:dst linearOffset:0 linearBytesPerRow:272 linearBytesPerImage:0];
        };
        auto *writable = mmap(nullptr, page, PROT_READ, MAP_SHARED, fd, 0);
        CHECK(writable != MAP_FAILED && !close(fd));
        bad([&] { read(writable, b.base); });
        CHECK(!munmap(writable, page));
        auto *p = static_cast<uint8_t *>(mmap(nullptr, 2 * page, PROT_READ, MAP_SHARED, ro, 0));
        CHECK(p != MAP_FAILED && !close(ro));
        read(p + 2 * page - l.size, b.base);
        CHECK(!std::memcmp(b.base, contents.data() + 2 * page - l.size, l.size) && b.base[l.size] == 0xbb);
        std::memset(b.base, 0xbb, page);
        bad([&] { read(p, p); });
        bad([&] { [l initializeTextureMemory:p]; });
        bad([&] { [l copyFromLinearBytes:b.base linearOffset:0 linearBytesPerRow:272 linearBytesPerImage:0
                        toTextureMemory:p textureSlice:0 textureLevel:0 textureRegion:full]; });
        CHECK(![device newTextureWithBytesNoCopy:p length:l.size descriptor:descriptor deallocator:nil]);
        CHECK(!mprotect(p + page, page, PROT_NONE));
        bad([&] { read(p + page - l.size + 1, b.base); });
        CHECK(!mprotect(p, page, PROT_NONE));
        bad([&] { read(p, b.base); });
        CHECK(std::all_of(b.base, b.base + page, [](uint8_t v) { return v == 0xbb; }));
        CHECK(!munmap(p, 2 * page));
    }

    auto staged = std::make_shared<PackedHost>(l.size);
    [l initializeTextureMemory:staged->base];
    [l copyFromLinearBytes:b.base linearOffset:0 linearBytesPerRow:272 linearBytesPerImage:0
           toTextureMemory:staged->base textureSlice:0 textureLevel:0 textureRegion:full];
    [l finalizeTextureMemory:staged->base];
    CHECK(!mprotect(staged->storage.base,staged->storage.bytes-page,PROT_READ));
    auto stagedStats = std::make_shared<Stats>();
    @autoreleasepool {
        auto reader = open(stagedStats, "role-qc");
        auto t = [reader newTextureWithBytesNoCopy:staged->base length:staged->bytes descriptor:descriptor
              deallocator:^(void *p, NSUInteger n) { staged->finish(p,n); }];
        CHECK(t && !t.buffer && !t.bufferBytesPerRow && t.bytesPerRow == 512 && !stagedStats->imports);
        std::array<uint8_t,16> got{};
        [t getBytes:got.data() bytesPerRow:16 fromRegion:MTLRegionMake2D(64,32,1,3) mipmapLevel:0];
        CHECK(std::all_of(got.begin(),got.end(),[](uint8_t v) { return v == 0xbb; }));
        auto last = MTLRegionMake2D(64,32,1,3);
        bad([&] { [t replaceRegion:last mipmapLevel:0 withBytes:got.data() bytesPerRow:16]; });
        auto out = [reader newBufferWithLength:16 options:0];
        auto queue = [reader newCommandQueue];
        for (bool write : {false,true}) {
            auto cmd = [queue commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            if (write) {
                std::memset(out.contents,0xef,16);
                [blit copyFromBuffer:out sourceOffset:0 sourceBytesPerRow:16 sourceBytesPerImage:0
                          sourceSize:last.size toTexture:t destinationSlice:0 destinationLevel:0
                   destinationOrigin:last.origin];
            } else {
                [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:last.origin sourceSize:last.size
                             toBuffer:out destinationOffset:0 destinationBytesPerRow:16 destinationBytesPerImage:0];
            }
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (write) CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError);
            else CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
                       !std::memcmp(got.data(),out.contents,16));
            CHECK(stagedStats->events.submissions == 1 && !std::memcmp(staged->base+staged->bytes-16,got.data(),16));
        }
    }
    staged->verify();

    // 60x4096 has 1024 packed 240-byte rows. Even when host address
    // and size are whole pages, the GPU cannot use that pitch directly.
    // Keep the CPU span claimed until the last blit and writeback retire.
    for (bool borrowed : {false,true}) {
        auto host = std::make_shared<Pages>((240*1024)/page);
        CHECK(host->bytes == 240*1024);
        std::memset(host->base,0x59,host->bytes);
        auto counts = std::make_shared<Stats>();
        @autoreleasepool {
            auto d = open(counts,"block");
            auto queue = [d newCommandQueue];
            auto cmd = borrowed ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            @autoreleasepool {
                MTLTextureDescriptor *td = [descriptor copy];
                td.width = 60;
                td.height = 4096;
                auto release = ^(void *p, NSUInteger n) {
                    CHECK(host->base[host->bytes-1] == 0xc3);
                    host->finish(p,n);
                };
                auto t = [d newTextureWithBytesNoCopy:host->base length:host->bytes descriptor:td deallocator:release];
                CHECK(t && !t.buffer && t.bytesPerRow == 256 && !counts->imports);
                CHECK(![d newBufferWithBytesNoCopy:host->base length:host->bytes options:0 deallocator:nil]);
                auto src = [d newBufferWithLength:16 options:0];
                std::memset(src.contents,0xc3,16);
                auto blit = [cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:16 sourceBytesPerImage:0
                          sourceSize:MTLSizeMake(4,4,1) toTexture:t destinationSlice:0 destinationLevel:0
                   destinationOrigin:MTLOriginMake(56,4092,0)];
                [blit endEncoding];
                [cmd commit];
                wait(counts->entered);
            }
            CHECK(!host->returned && host->base[host->bytes-1] == 0x59);
            dispatch_semaphore_signal(counts->release);
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
        }
        host->verify();
        auto *last = host->base+host->bytes-16;
        CHECK(std::all_of(host->base,last,[](uint8_t v) { return v == 0x59; }));
        CHECK(std::all_of(last,last+16,[](uint8_t v) { return v == 0xc3; }));
        CHECK(counts->events.submissions == 1 && counts->events.allocations == counts->events.frees);
    }

    // A matching pitch may still lack FDL's tail. Start with dirty BO
    // memory so the test detects untouched padding, independently of malloc.
    auto tail = std::make_shared<PackedHost>(256);
    auto tailStats = std::make_shared<Stats>();
    @autoreleasepool {
        auto reader = open(tailStats, "dirty-stage");
        MTLTextureDescriptor *td = [descriptor copy];
        td.width = 64;
        td.height = 4;
        auto layout = [reader newTextureLayoutWithDescriptor:td isHeapOrBufferBacked:NO];
        CHECK(layout && layout.size == tail->bytes);
        auto release = ^(void *p, NSUInteger n) { tail->finish(p,n); };
        auto t = [reader newTextureWithBytesNoCopy:tail->base length:tail->bytes descriptor:td deallocator:release];
        CHECK(t && !t.buffer && t.bytesPerRow == 256 && !tailStats->imports);
        const auto *gpu = static_cast<const uint8_t *>(t.backing->contents());
        CHECK(t.backing->length() > tail->bytes && !std::memcmp(gpu,tail->base,tail->bytes));
        CHECK(std::all_of(gpu+tail->bytes,gpu+t.allocatedSize,[](uint8_t v) { return !v; }));
        CHECK(!mprotect(tail->storage.base,tail->storage.bytes-page,PROT_READ));
        std::array<uint8_t,16> data{};
        auto first = MTLRegionMake2D(0,0,4,4);
        bad([&] { [t replaceRegion:first mipmapLevel:0 withBytes:data.data() bytesPerRow:16]; });
        CHECK(!mprotect(tail->storage.base,tail->storage.bytes-page,PROT_READ | PROT_WRITE));
        [t replaceRegion:first mipmapLevel:0 withBytes:data.data() bytesPerRow:16];
        CHECK(!std::memcmp(gpu,tail->base,tail->bytes) && !std::memcmp(data.data(),tail->base,16));
    }
    tail->verify();

    // Explicit native imports with the previous page-padded shape still
    // use the original buffer-view path. They are not plain file storage.
    auto native = std::make_shared<Pages>(16384/page);
    @autoreleasepool {
        std::memset(native->base,0xab,native->bytes);
        std::memset(native->base+8*512+256,0x7d,16);
        auto t = [device newTextureWithBytesNoCopy:native->base length:native->bytes descriptor:descriptor
              deallocator:^(void *p, NSUInteger n) { native->finish(p,n); }];
        CHECK(t && t.buffer.contents == native->base && t.bufferBytesPerRow == 512);
        std::array<uint8_t,16> got{};
        [t getBytes:got.data() bytesPerRow:16 fromRegion:MTLRegionMake2D(64,32,1,3) mipmapLevel:0];
        CHECK(std::all_of(got.begin(),got.end(),[](uint8_t v) { return v == 0x7d; }));
    }
    native->verify();
    CHECK(stats->imports == 1 && stats->freed == 1);
    constexpr MTLPixelFormat srgb[] {
        MTLPixelFormatASTC_4x4_sRGB, MTLPixelFormatASTC_5x4_sRGB, MTLPixelFormatASTC_5x5_sRGB,
        MTLPixelFormatASTC_6x5_sRGB, MTLPixelFormatASTC_6x6_sRGB, MTLPixelFormatASTC_8x5_sRGB,
        MTLPixelFormatASTC_8x6_sRGB, MTLPixelFormatASTC_8x8_sRGB, MTLPixelFormatASTC_10x5_sRGB,
        MTLPixelFormatASTC_10x6_sRGB, MTLPixelFormatASTC_10x8_sRGB, MTLPixelFormatASTC_10x10_sRGB,
        MTLPixelFormatASTC_12x10_sRGB, MTLPixelFormatASTC_12x12_sRGB
    };
    for (bool encoded : {false,true}) for (unsigned i=0; i<14; ++i) {
        const unsigned linear = 204+i+(i>=5);
        const unsigned fmt = encoded ? unsigned(srgb[i]) : linear;
        const auto block = xmetal::astcBlock(fmt);
        CHECK(block && block.width == xmetal::astcBlock(linear).width &&
              block.height == xmetal::astcBlock(linear).height);
        const unsigned w = i == 0 ? 1272 : 17*block.width-1;
        const unsigned h = i == 0 ? 2772 : 6*block.height-1;
        auto td = targetDescriptor(w,h);
        td.usage = MTLTextureUsageShaderRead;
        td.pixelFormat = MTLPixelFormat(fmt);
        auto layout = layoutFor(td);
        CHECK(layout && layout.copyGranularity.width == block.width &&
              layout.copyGranularity.height == block.height && layout.copyGranularity.depth == 1);
        CHECK(!layout.watermark.words[0] && !layout.watermark.words[1]);
        const size_t row = block.rowBytes(w), rows = block.rows(h), pitch = (row+255)&~size_t(255);
        CHECK(layout.alignment == 64 && layout.size == row*rows);
        if (i == 0) CHECK(row == 5088 && pitch == 5120 && rows == 693 && layout.size == 3525984);
        auto m = std::make_shared<PackedHost>(layout.size);
        const size_t offset=32, stride=row+16, plane=(rows-1)*stride+row;
        std::vector<uint8_t> source(offset+plane+16,0xbf), expected(layout.size,0);
        for (size_t y=0; y<rows; ++y) for (size_t x=0; x<row; x+=16) {
            // LDR ASTC constant-color blocks with varying endpoints.
            const uint16_t bytes[]{0xfdfc,0xffff,0xffff,0xffff,uint16_t(x),uint16_t(y),uint16_t(fmt),0xffff};
            std::memcpy(source.data()+offset+y*stride+x,bytes,16);
            std::memcpy(expected.data()+row*y+x,bytes,16);
        }
        td.width = 1; // Layout survives mutation of its input descriptor.
        std::memset(m->base,0xa5,m->bytes);
        [layout initializeTextureMemory:m->base];
        auto region = MTLRegionMake2D(0,0,w,h);
        [layout copyFromLinearBytes:source.data() linearOffset:offset linearBytesPerRow:stride
                linearBytesPerImage:plane toTextureMemory:m->base textureSlice:0 textureLevel:0 textureRegion:region];
        CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
        std::vector<uint8_t> destination(source.size(),0xbf);
        [layout copyFromTextureMemory:m->base textureSlice:0 textureLevel:0 textureRegion:region
                        toLinearBytes:destination.data() linearOffset:offset
                    linearBytesPerRow:stride linearBytesPerImage:0];
        CHECK(source == destination);
        auto last = MTLRegionMake2D((row/16-1)*block.width, (rows-1)*block.height,
                                   w-(row/16-1)*block.width, h-(rows-1)*block.height);
        [layout copyFromLinearBytes:source.data() linearOffset:offset linearBytesPerRow:16 linearBytesPerImage:0
                    toTextureMemory:m->base textureSlice:0 textureLevel:0 textureRegion:last];
        std::memcpy(expected.data()+row*rows-16,source.data()+offset,16);
        [layout finalizeTextureMemory:m->base];
        CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
        td.width = w;
        auto release = ^(void *p, NSUInteger n) { m->finish(p,n); };
        std::shared_ptr<Buffer> hold;
        @autoreleasepool {
            CHECK(![device newTextureWithBytesNoCopy:m->base length:m->bytes-1 descriptor:td deallocator:release]);
            CHECK(![device newTextureWithBytesNoCopy:m->base length:m->bytes+1 descriptor:td deallocator:release]);
            auto t = [device newTextureWithBytesNoCopy:m->base length:m->bytes descriptor:td deallocator:release];
            CHECK(t && !t.buffer && !t.bufferBytesPerRow && t.bytesPerRow == pitch &&
                  t.width == w && t.height == h && !m->returned);
            CHECK(t.storageMode == MTLStorageModeShared && t.hazardTrackingMode == MTLHazardTrackingModeTracked);
            CHECK(![device newTextureWithBytesNoCopy:m->base length:m->bytes descriptor:td deallocator:release]);
            bad([&] { [layout initializeTextureMemory:m->base]; });
            auto *buffer = t.backing;
            const auto *gpu = static_cast<const uint8_t *>(buffer->contents());
            CHECK(gpu && buffer->length() >= pitch*rows && buffer->length() <= buffer->allocatedSize());
            for (size_t y = 0; y < rows; ++y) {
                CHECK(!std::memcmp(gpu+y*pitch,expected.data()+row*y,row));
                CHECK(std::all_of(gpu+y*pitch+row,gpu+(y+1)*pitch,[](uint8_t v) { return !v; }));
            }
            CHECK(std::all_of(gpu+rows*pitch,gpu+buffer->allocatedSize(),[](uint8_t v) { return !v; }));
            xmetal::air::TextureBinding binding{0,storageFormat(td.pixelFormat),1,w,h,1,1,1,1,
                buffer->gpuAddress(),buffer->allocatedSize(),0,t.bytesPerRow,true};
            uint32_t words[16]{};
            CHECK(sm8850gpu::compute::texture_detail::fragmentView(words,binding,buffer->length(),false));
            CHECK((words[3]&255) == 0xc1+i && words[2] == (w|(h<<15)));
            CHECK(bool(words[4]&0x20) == encoded && unsigned(t.pixelFormat) == fmt);
            std::array<uint8_t,16> got{};
            [t getBytes:got.data() bytesPerRow:16 fromRegion:last mipmapLevel:0];
            CHECK(!std::memcmp(got.data(),source.data()+offset,16));
            std::memcpy(expected.data()+m->bytes-16,source.data()+offset+16,16);
            [t replaceRegion:last mipmapLevel:0 withBytes:source.data()+offset+16 bytesPerRow:16];
            CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
            CHECK(!std::memcmp(gpu+pitch*(rows-1)+row-16,source.data()+offset+16,16));
            if (!i) {
                // Change caller bytes after creation. Read through a real
                // staged CP_MEMCPY submission, then write a different block.
                std::memcpy(m->base+m->bytes-16,source.data()+offset+32,16);
                auto transfer = [device newBufferWithLength:16 options:0];
                for (bool write : {false,true}) {
                    auto cmd = [[device newCommandQueue] commandBuffer];
                    auto blit = [cmd blitCommandEncoder];
                    if (write) {
                        std::memcpy(transfer.contents,source.data()+offset+48,16);
                        [blit copyFromBuffer:transfer sourceOffset:0 sourceBytesPerRow:16 sourceBytesPerImage:0
                                  sourceSize:last.size toTexture:t destinationSlice:0 destinationLevel:0
                           destinationOrigin:last.origin];
                    } else {
                        [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:last.origin
                                   sourceSize:last.size toBuffer:transfer destinationOffset:0
                       destinationBytesPerRow:16 destinationBytesPerImage:0];
                    }
                    [blit endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
                    const auto *value = source.data()+offset+(write ? 48 : 32);
                    CHECK(!std::memcmp(transfer.contents,value,16));
                    std::memcpy(expected.data()+m->bytes-16,value,16);
                    CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
                }
            }
            hold = [t pinBacking];
        }
        CHECK(hold && !m->returned);
        hold.reset();
        m->verify();
    }
    CHECK(stats->imports == 1 && stats->freed == 1 && stats->events.submissions == 4);
    CHECK(!device.currentAllocatedSize && stats->events.allocations == stats->events.frees);
    std::puts("PASS plain ASTC LDR/sRGB, 28 formats, guarded staging, 5088/5120 blits, native import and lifetime");
}

void ownedASTC()
{
    static_assert(MTLPixelFormatASTC_4x4_LDR == 204);
    auto stats=std::make_shared<Stats>();
    auto device=open(stats,"qc");
    constexpr unsigned w=4092,h=868,row=16368,pitch=16384,rows=217;
    auto d=targetDescriptor(w,h);
    d.pixelFormat=MTLPixelFormatASTC_4x4_LDR;
    d.usage=MTLTextureUsageShaderRead;
    d.storageMode=MTLStorageModeShared;
    auto t=[device newTextureWithDescriptor:d];
    CHECK(t && !t.buffer && t.pixelFormat==d.pixelFormat && t.bytesPerRow==pitch &&
          t.width==w && t.height==h && t.arrayLength==1 && t.mipmapLevelCount==1);
    auto *b=t.backing;
    CHECK(b && b->length()>=pitch*rows);
    const std::array<uint16_t,8> block{0xfdfc,0xffff,0xffff,0xffff,0x1234,0x5678,0xabcd,0xffff};
    std::array<uint16_t,8> out{};
    const auto edge=MTLRegionMake2D(w-4,h-4,4,4);
    [t replaceRegion:edge mipmapLevel:0 withBytes:block.data() bytesPerRow:sizeof(block)];
    [t getBytes:out.data() bytesPerRow:sizeof(out) fromRegion:edge mipmapLevel:0];
    const auto *gpu=static_cast<const uint8_t *>(b->contents());
    CHECK(out==block && gpu && !std::memcmp(gpu+pitch*(rows-1)+row-sizeof(block),block.data(),sizeof(block)));
    const xmetal::air::TextureBinding binding{0,storageFormat(t.pixelFormat),1,w,h,1,1,1,1,
        b->gpuAddress(),b->allocatedSize(),0,pitch,true};
    uint32_t words[16]{};
    CHECK(sm8850gpu::compute::texture_detail::fragmentView(words,binding,b->length(),false));
    CHECK((words[3]&255)==0xc1 && words[2]==(w|(h<<15)) && !(words[4]&0x20));
    CHECK(!sm8850gpu::compute::texture_detail::fragmentView(words,binding,b->length()-1,false));
    for (unsigned i=0;i<5;++i) {
        MTLTextureDescriptor *bad=[d copy];
        if (i==0) bad.usage|=MTLTextureUsageRenderTarget;
        if (i==1) bad.usage|=MTLTextureUsageShaderWrite;
        if (i==2) bad.storageMode=MTLStorageModeMemoryless;
        if (i==3) bad.mipmapLevelCount=2;
        if (i==4) bad.width=16385;
        CHECK(![device newTextureWithDescriptor:bad]);
    }
    std::puts("PASS owned ASTC 4x4 LDR 4092x868 block upload, readback, A840 descriptor and rejects");
}

void astc()
{
    auto stats = std::make_shared<Stats>();
    auto d = open(stats);
    unsigned code = 0xc1;
    for (unsigned i=204; i<=218; ++i) {
        auto m = std::make_shared<Pages>(1);
        const auto block = xmetal::astcBlock(i);
        const auto format = MTLPixelFormat(i);
        auto td = targetDescriptor(block ? 16*block.width-1 : 64, block ? (page/256)*block.height-1 : 64);
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        td.pixelFormat = format;
        auto release = ^(void *p, NSUInteger n) { m->finish(p,n); };
        @autoreleasepool {
            auto t = [d newTextureWithBytesNoCopy:m->base length:page descriptor:td deallocator:release];
            if (i == 209) { CHECK(!t && !m->returned); continue; }
            CHECK(t && t.buffer.contents == m->base && t.bufferBytesPerRow == 256 && !t.bufferOffset);
            auto *b = t.backing;
            xmetal::air::TextureBinding binding{0,storageFormat(format),1,uint32_t(td.width),uint32_t(td.height),
                1,1,1,1,b->gpuAddress(),b->allocatedSize(),0,t.bytesPerRow,true};
            uint32_t words[16]{};
            CHECK(sm8850gpu::compute::texture_detail::fragmentView(words,binding,b->length(),false));
            CHECK((words[3]&255) == code++ && words[2] == (td.width|(td.height<<15)));
            auto r = MTLRegionMake2D(15*block.width,(page/256-1)*block.height,block.width-1,block.height-1);
            std::array<uint8_t,16> src{}, got{};
            src.fill(uint8_t(i));
            [t replaceRegion:r mipmapLevel:0 withBytes:src.data() bytesPerRow:16];
            [t getBytes:got.data() bytesPerRow:16 fromRegion:r mipmapLevel:0];
            CHECK(src == got && !std::memcmp(m->base+page-16,src.data(),16));
            auto dest = [d newBufferWithLength:16 options:0];
            auto cmd = [[d newCommandQueue] commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:r.origin sourceSize:r.size
                         toBuffer:dest destinationOffset:0 destinationBytesPerRow:16 destinationBytesPerImage:0];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && !std::memcmp(dest.contents,src.data(),16));
            ++r.origin.x;
            --r.size.width;
            @try { [t getBytes:got.data() bytesPerRow:16 fromRegion:r mipmapLevel:0]; CHECK(false); }
            @catch (NSException *e) { CHECK([e.name isEqualToString:NSInvalidArgumentException]); }
        }
        m->verify();
    }
    CHECK(code == 0xcf && stats->imports == 14 && stats->freed == 14);
    CHECK(stats->events.submissions == 14 && stats->events.waits == 14);
    CHECK(stats->events.allocations == stats->events.frees + 1 &&
          d.currentAllocatedSize == sm8850gpu::blit::pageBytes);
}

void linear()
{
    auto stats = std::make_shared<Stats>();
    auto d = open(stats);
    for (int direct : {0,1}) {
        auto m = std::make_shared<Pages>(direct ? 1 : 2);
        auto td = targetDescriptor(64,page/256);
        td.usage = MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        auto release = ^(void *p, NSUInteger n) { m->finish(p,n); };
        const auto offset = direct ? 0 : 256;
        @autoreleasepool {
            xMetalTexture *t;
            if (direct) {
                CHECK(![d newTextureWithBytesNoCopy:m->base length:m->bytes-1 descriptor:td deallocator:release]);
                t = [d newTextureWithBytesNoCopy:m->base length:m->bytes descriptor:td deallocator:release];
            } else {
                auto b = [d newBufferWithBytesNoCopy:m->base length:m->bytes options:0 deallocator:release];
                CHECK(![b newLinearTextureWithDescriptor:td offset:4 bytesPerRow:256 bytesPerImage:page]);
                CHECK(![b newLinearTextureWithDescriptor:td offset:offset bytesPerRow:256 bytesPerImage:page-4]);
                t = [b newLinearTextureWithDescriptor:td offset:offset bytesPerRow:256 bytesPerImage:page];
                CHECK(t && t.buffer == b);
            }
            CHECK(t && t.buffer.contents == m->base && t.bufferOffset == NSUInteger(offset) &&
                  t.bufferBytesPerRow == 256 && !t.iosurface && !m->returned);
            uint32_t value = 0x13579bdfu, got = 0;
            auto r = MTLRegionMake2D(63,page/256-1,1,1);
            std::memcpy(m->base+offset+page-4,&value,4);
            [t getBytes:&got bytesPerRow:4 fromRegion:r mipmapLevel:0];
            CHECK(got == value);
            value ^= 0xffffffffu;
            [t replaceRegion:r mipmapLevel:0 withBytes:&value bytesPerRow:4];
            CHECK(!std::memcmp(m->base+offset+page-4,&value,4));
        }
        m->verify();
    }
    CHECK(stats->imports == 2 && stats->freed == 2 && !d.currentAllocatedSize);
}
#endif

void pin()
{
    auto s = std::make_shared<Stats>();
    auto d = open(s);
    auto m = std::make_shared<Pages>(1);
    std::shared_ptr<Buffer> keep;
    __weak xMetalBuffer *weak;
    @autoreleasepool {
        auto b = [d newBufferWithBytesNoCopy:m->base length:page options:0
            deallocator:^(void *p, NSUInteger n) {
                CHECK(s->freed == 1);
                // Reenter the same session. A callback under its mutex would
                // deadlock. The original claim stays excluded until return.
                CHECK(![d newBufferWithBytesNoCopy:p length:n options:0 deallocator:nil]);
                auto next = [d newBufferWithLength:32 options:0];
                CHECK(next && next.length == 32);
                m->finish(p, n);
            }];
        CHECK(b && b.device == d && d.currentAllocatedSize == page);
        weak = b;
        keep = [b pinBacking];
    }
    CHECK(!weak && keep && !s->freed && !m->returned && d.currentAllocatedSize == page);
    keep.reset();
    m->verify();
    CHECK(s->imports == 1 && s->mapped == 1 && s->freed == 1);
}

void race()
{
    constexpr size_t count = 8;
    auto m = std::make_shared<Pages>(2);
    for (size_t pass = 0; pass < 12; ++pass) {
        std::array<std::thread, count> workers;
        std::atomic<size_t> ready{0}, attempted{0}, succeeded{0};
        for (auto &worker : workers) worker = std::thread([&] {
            @autoreleasepool {
                auto counters = std::make_shared<Stats>();
                auto d = open(counters);
                ++ready;
                while (ready != count) std::this_thread::yield();
                auto b = [d newBufferWithBytesNoCopy:m->base length:m->bytes options:0 deallocator:nil];
                if (b) ++succeeded;
                ++attempted;
                while (attempted != count) std::this_thread::yield();
                CHECK(!b || (b.contents == m->base && counters->imports == 1));
            }
        });
        for (auto &worker : workers) worker.join();
        CHECK(succeeded == 1);
    }
}

void stagedFallback()
{
    for (const std::string &mode : {"role", "role-async", "deny", "readonly", "missing"}) {
        auto source = std::make_shared<Pages>(2), dest = std::make_shared<Pages>(2);
        std::vector<uint8_t> expected(dest->bytes, 0xa7);
        std::memset(dest->base, 0xa7, dest->bytes);
        auto counters = std::make_shared<Stats>();
        auto &s = *counters;
        @autoreleasepool {
            auto d = open(counters, mode);
            auto queue = [d newCommandQueue];
            auto src = [d newBufferWithBytesNoCopy:source->base length:source->bytes
                options:MTLResourceStorageModeShared
                deallocator:^(void *p, NSUInteger n) { source->finish(p, n); }];
            auto dst = [d newBufferWithBytesNoCopy:dest->base length:dest->bytes
                options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked
                deallocator:^(void *p, NSUInteger n) { dest->finish(p, n); }];
            CHECK(src && dst && src.contents == source->base && dst.contents == dest->base &&
                  src.length == source->bytes && dst.length == dest->bytes &&
                  d.currentAllocatedSize == source->bytes + dest->bytes);
            CHECK(s.events.allocations == 2);
            if (mode == "role" || mode == "role-async" || mode == "missing") CHECK(!s.imports && !s.mapped && !s.freed);
            if (mode == "deny") CHECK(s.imports == 2 && !s.mapped && !s.freed);
            if (mode == "readonly") CHECK(s.imports == 2 && s.mapped == 2 && s.freed == 2);
            for (size_t i = 0; i < source->bytes; ++i) source->base[i] = uint8_t(i * 31 + 7);
            const size_t from = page - 16, to = 56, size = page + 4;
            std::memcpy(expected.data() + to, source->base + from, size);
            auto cmd = [queue commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:src sourceOffset:from toBuffer:dst destinationOffset:to size:size];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            CHECK(!std::memcmp(expected.data(), dest->base, dest->bytes));
        }
        source->verify();
        dest->verify();
        CHECK(s.events.frees == s.events.allocations && s.events.submissions == 1 && s.events.waits == 1);
    }

    // Unretained staged lifetime (serial & concurrentWait): deallocator waits for GPU completion and writeback.
    for (const std::string &mode : {"role-block", "role-async-block"})
    for (bool borrowed : {false, true}) {
        auto source = std::make_shared<Pages>(2), dest = std::make_shared<Pages>(2);
        std::vector<uint8_t> expected(dest->bytes, 0x5c);
        std::memset(dest->base, 0x5c, dest->bytes);
        auto counters = std::make_shared<Stats>();
        auto &s = *counters;
        @autoreleasepool {
            auto d = open(counters, mode);
            auto queue = [d newCommandQueue];
            auto cmd = borrowed ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            @autoreleasepool {
                auto src = [d newBufferWithBytesNoCopy:source->base length:source->bytes options:0
                    deallocator:^(void *p, NSUInteger n) { source->finish(p, n); }];
                auto dst = [d newBufferWithBytesNoCopy:dest->base length:dest->bytes options:0
                    deallocator:^(void *p, NSUInteger n) { dest->finish(p, n); }];
                CHECK(src && dst && !s.imports && s.events.allocations == 2);
                for (size_t i = 0; i < source->bytes; ++i) source->base[i] = uint8_t(i * 19 + 3);
                std::memcpy(expected.data() + 64, source->base + 32, page);
                auto enc = [cmd blitCommandEncoder];
                [enc copyFromBuffer:src sourceOffset:32 toBuffer:dst destinationOffset:64 size:page];
                [enc endEncoding];
                [cmd commit];
                wait(s.entered);
                CHECK(!source->returned && !dest->returned);
            }
            CHECK(!source->returned && !dest->returned);
            dispatch_semaphore_signal(s.release);
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        }
        source->verify();
        dest->verify();
        CHECK(!std::memcmp(expected.data(), dest->base, dest->bytes));
        CHECK(s.events.frees == s.events.allocations);
    }

    // Invalid inputs remain strictly rejected when host import falls back to staging.
    {
        auto counters = std::make_shared<Stats>();
        auto d = open(counters, "role");
        auto m = std::make_shared<Pages>(2);
        auto rejected = [&](void *p, size_t n) {
            CHECK(![d newBufferWithBytesNoCopy:p length:n options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
        };
        rejected(nullptr, page);
        rejected(m->base, 0);
        rejected(m->base, d.maxBufferLength + page);
        rejected(reinterpret_cast<void *>(UINTPTR_MAX - page + 1), page);
        auto protNone = std::make_shared<Pages>(1);
        CHECK(!mprotect(protNone->base, protNone->bytes, PROT_NONE));
        rejected(protNone->base, protNone->bytes);
        void *gone = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK(gone != MAP_FAILED && !munmap(gone, page));
        rejected(gone, page);
        CHECK(!counters->imports && !counters->events.allocations);
    }
    std::puts("PASS staged no-copy fallback (role/deny/readonly/missing), lifetime and strict rejection");
}

#if defined(XMETAL_FDL)
void writableNoCopy()
{
    // Both page-backed imports and unaligned heap ranges must preserve the
    // caller's address and byte count. A writable staging BO alone must
    // never make a read-only host mapping a writable texture.
    for (auto mode : {"","role"})
    for (bool slice : {false,true})
    for (bool readOnly : {false,true}) {
        const size_t row = slice ? 384 : 256, width = slice ? 82 : 64, height = slice ? 70 : page/256;
        const size_t bytes = row*height, start = slice ? 32 : 0;
        auto m = std::make_shared<Pages>((start+bytes+page-1)/page);
        auto stats = std::make_shared<Stats>();
        auto ptr = m->base+start;
        std::memset(m->base,0x5a,m->bytes);
        if (readOnly) CHECK(!mprotect(m->base,m->bytes,PROT_READ));
        @autoreleasepool {
            auto d = open(stats,mode);
            auto b = [d newBufferWithBytesNoCopy:ptr length:bytes options:0 deallocator:^(void *p, NSUInteger n) {
                CHECK(p==ptr && n==bytes);
                m->finish(m->base,m->bytes);
            }];
            CHECK(b && [b contents]==ptr && b.length==bytes);
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:width height:height mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
                       MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
            td.resourceOptions = MTLResourceStorageModeShared;
            auto t = [b newTextureWithDescriptor:td offset:0 bytesPerRow:row];
            CHECK(bool(t)==!readOnly);
            if (t) {
                CHECK([t buffer]==b && ![t bufferOffset] && [t bufferBytesPerRow]==row);
                auto alias = [t newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
                CHECK(alias && [alias buffer]==b && [alias parentTexture]==t);
                b=nil;
                t=nil;
                CHECK(!m->returned);
                const auto last = MTLRegionMake2D(width-1,height-1,1,1);
                const uint32_t pixel = 0x5476cd12;
                uint32_t got = 0;
                [alias replaceRegion:last mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
                [alias getBytes:&got bytesPerRow:4 fromRegion:last mipmapLevel:0];
                CHECK(got==pixel);
                std::vector<uint8_t> expected(m->bytes,0x5a);
                std::memcpy(expected.data()+start+(height-1)*row+4*(width-1),&pixel,4);
                CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
                // Replay the command stream in Transport and inspect the
                // original host range only after the completion fence.
                auto src = [d newBufferWithLength:4 options:0];
                const uint32_t first = 0xdb370619;
                std::memcpy([src contents],&first,4);
                auto queue = [d newCommandQueue];
                auto cmd = [queue commandBuffer];
                auto blit = [cmd blitCommandEncoder];
                [blit copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:4 sourceBytesPerImage:0
                          sourceSize:MTLSizeMake(1,1,1) toTexture:alias destinationSlice:0 destinationLevel:0
                   destinationOrigin:MTLOriginMake(0,0,0)];
                [blit endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(!cmd.error && cmd.submittedFence && stats->events.waits==1);
                std::memcpy(expected.data()+start,&first,4);
                CHECK(!std::memcmp(m->base,expected.data(),m->bytes));
            }
        }
        m->verify();
    }
    std::puts("PASS no-copy read/write render textures, direct and staged aliases, row guards and read-only rejection");
}

void stagedTextureTail()
{
    // Unaligned no-copy host buffers need no permission to read beyond
    // their end. The GPU may need an extra page for LOAD's 16x4 rounding.
    constexpr size_t gpuPage=sm8850gpu::blit::pageBytes;
    for (bool compact : {false,true})
    for (bool readOnly : {false,true}) {
        const size_t width=compact ? 8 : 90, height=compact ? 256 : 90;
        const size_t pitch=compact ? 64 : 768, bytes=pitch*height;
        const size_t rounded=(bytes+gpuPage-1)&~(gpuPage-1);
        auto m=std::make_shared<Pages>((bytes+32+page-1)/page);
        std::memset(m->base,0x6b,m->bytes);
        if (readOnly) CHECK(!mprotect(m->base,m->bytes,PROT_READ));
        @autoreleasepool {
            auto stats=std::make_shared<Stats>();
            auto d=open(stats,"dirty-stage");
            auto b=[d newBufferWithBytesNoCopy:m->base+32 length:bytes options:0 deallocator:nil];
            CHECK(b && b.length==bytes && [b contents]==m->base+32 && !stats->imports);
            CHECK(b.allocatedSize==rounded+(readOnly ? 0 : gpuPage));
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                         width:width height:height mipmapped:NO];
            desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget;
            desc.storageMode=MTLStorageModeShared;
            auto t=[b newTextureWithDescriptor:desc offset:0 bytesPerRow:pitch];
            CHECK(bool(t)==!readOnly);
            if (t) {
                const auto *gpu=static_cast<const uint8_t *>(b.backing->contents());
                CHECK(gpu && !std::memcmp(gpu,m->base+32,bytes));
                CHECK(std::all_of(gpu+bytes,gpu+b.allocatedSize,[](uint8_t v){return !v;}));
                desc.height=height+1;
                CHECK(![b newTextureWithDescriptor:desc offset:0 bytesPerRow:pitch]);
            }
        }
        CHECK(std::all_of(m->base,m->base+m->bytes,[](uint8_t v){return v==0x6b;}));
    }
    // An actual direct mapping cannot borrow the next page.
    auto m=std::make_shared<Pages>(std::max(size_t(1),16384/page));
    auto stats=std::make_shared<Stats>();
    auto d=open(stats);
    auto b=[d newBufferWithBytesNoCopy:m->base length:m->bytes options:0 deallocator:nil];
    CHECK(b && stats->imports==1 && b.allocatedSize==m->bytes);
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                 width:8 height:m->bytes/64 mipmapped:NO];
    desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite|MTLTextureUsageRenderTarget;
    desc.storageMode=MTLStorageModeShared;
    CHECK(![b newTextureWithDescriptor:desc offset:0 bytesPerRow:64]);
    // Failure of the optional guard must preserve the original no-copy
    // buffer contract. The unpadded writable texture still fails closed.
    auto other=std::make_shared<Pages>((16384+32+page-1)/page);
    auto limited=std::make_shared<Stats>();
    Transport *transport=nullptr;
    auto peer=open(limited,"no-tail",&transport);
    auto plain=[peer newBufferWithBytesNoCopy:other->base+32 length:16384 options:0 deallocator:nil];
    CHECK(plain && transport->refusedTail && plain.allocatedSize==16384 && plain.length==16384);
    desc.height=256;
    CHECK(![plain newTextureWithDescriptor:desc offset:0 bytesPerRow:64]);
    desc.usage=MTLTextureUsageShaderRead;
    CHECK([plain newTextureWithDescriptor:desc offset:0 bytesPerRow:64]);
    std::puts("PASS zeroed staging tail, logical and direct boundaries, optional tail denied under pressure");
}

void readonlySampling()
{
    struct Case {
        size_t length, width, height, bpr, bpi;
        MTLPixelFormat format;
        size_t texelBytes;
    };
    const std::array<Case, 4> cases{{
        {0x001000,  256,   1, 2048,    2048, MTLPixelFormatRGBA16Float, 8},
        {0x029000, 1152,  72, 2304,  165888, MTLPixelFormatRG8Unorm,    2},
        {0x247000, 1280, 932, 2560, 2385920, MTLPixelFormatRG8Unorm,    2},
        {0x035000,  626, 168, 1280,  215012, MTLPixelFormatRG8Unorm,    2},
    }};
    for (const std::string &mode : {"role-qc", "qc"}) {
        for (const auto &c : cases) {
            const size_t pages = (c.length + page - 1) / page;
            auto m = std::make_shared<Pages>(pages);
            CHECK(m->bytes == pages * page && m->bytes >= c.length);
            for (size_t i = 0; i < c.bpi; ++i) m->base[i] = uint8_t((i * 131 + c.width) & 0xffu);
            CHECK(!mprotect(m->base, m->bytes, PROT_READ));
            auto counters = std::make_shared<Stats>();
            @autoreleasepool {
                auto d = open(counters, mode);
                auto b = [d newBufferWithBytesNoCopy:m->base length:m->bytes options:MTLResourceStorageModeShared
                    deallocator:^(void *p, NSUInteger n) { m->finish(p, n); }];
                CHECK(b && b.contents == m->base && b.length == m->bytes && !counters->imports);
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:c.format
                                                                             width:c.width height:c.height mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                td.storageMode = MTLStorageModeShared;
                if (c.bpi < c.bpr * c.height) {
                    CHECK(![b newLinearTextureWithDescriptor:td offset:0 bytesPerRow:c.bpr bytesPerImage:c.bpi - c.texelBytes]);
                }
                auto t = [b newLinearTextureWithDescriptor:td offset:0 bytesPerRow:c.bpr bytesPerImage:c.bpi];
                CHECK(t && t.buffer == b && t.bufferOffset == 0 && t.bufferBytesPerRow == c.bpr);
                // CPU read via getBytes succeeds; CPU write via replaceRegion throws without crashing.
                const size_t sampleCols = 4;
                const size_t sampleBytes = sampleCols * c.texelBytes;
                const size_t lastRow = c.height - 1;
                const size_t startCol = c.width - sampleCols;
                std::vector<uint8_t> got(sampleBytes, 0);
                const uint8_t *expectedRow = m->base + lastRow * c.bpr + startCol * c.texelBytes;
                auto region = MTLRegionMake2D(startCol, lastRow, sampleCols, 1);
                [t getBytes:got.data() bytesPerRow:sampleBytes fromRegion:region mipmapLevel:0];
                CHECK(!std::memcmp(got.data(), expectedRow, sampleBytes));
                @try {
                    [t replaceRegion:region mipmapLevel:0 withBytes:got.data() bytesPerRow:sampleBytes];
                    CHECK(false);
                } @catch (NSException *e) {
                    CHECK([e.name isEqualToString:NSInvalidArgumentException]);
                }
                // GPU read-only copy from the linear texture on PROT_READ memory never writes back or crashes.
                auto out = [d newBufferWithLength:sampleBytes options:0];
                auto queue = [d newCommandQueue];
                auto cmd = [queue commandBuffer];
                auto blit = [cmd blitCommandEncoder];
                [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:region.origin sourceSize:region.size
                             toBuffer:out destinationOffset:0 destinationBytesPerRow:sampleBytes destinationBytesPerImage:0];
                [blit endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                CHECK(!std::memcmp(out.contents, expectedRow, sampleBytes));
                // Attempting a GPU write to a PROT_READ staged buffer fails cleanly without SIGSEGV/SIGBUS.
                if (c.length == 0x001000) {
                    auto src = [d newBufferWithLength:page options:0];
                    std::memset(src.contents, 0xee, page);
                    auto bad = [queue commandBuffer];
                    auto badBlit = [bad blitCommandEncoder];
                    [badBlit copyFromBuffer:src sourceOffset:0 toBuffer:b destinationOffset:0 size:page];
                    [badBlit endEncoding];
                    [bad commit];
                    [bad waitUntilCompleted];
                    CHECK(bad.status == MTLCommandBufferStatusError && bad.error);
                }
            }
            m->verify();
            CHECK(counters->events.frees == counters->events.allocations);
        }
    }
    std::puts("PASS read-only mprotect(PROT_READ) QuartzCore linear textures (256x1, 1152x72, 1280x932, 626x168 bpi=215012)");
}
#endif

void failure(const std::string &mode)
{
    if (mode == "role-timeout" || mode == "role-fault") {
        auto source = std::make_shared<Pages>(1), dest = std::make_shared<Pages>(1);
        std::memset(source->base, 0x33, source->bytes);
        std::memset(dest->base, 0xa7, dest->bytes);
        std::vector<uint8_t> untouched(dest->bytes, 0xa7);
        auto s = std::make_shared<Stats>();
        @autoreleasepool {
            auto d = open(s, mode);
            auto queue = [d newCommandQueue];
            auto src = [d newBufferWithBytesNoCopy:source->base length:source->bytes options:0
                deallocator:^(void *, NSUInteger) { std::abort(); }];
            auto dst = [d newBufferWithBytesNoCopy:dest->base length:dest->bytes options:0
                deallocator:^(void *, NSUInteger) { std::abort(); }];
            CHECK(src && dst && !s->imports && s->events.allocations == 2);
            auto cmd = [queue commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:page];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error);
        }
        CHECK(!std::memcmp(untouched.data(), dest->base, dest->bytes));
        CHECK(!source->returned && !dest->returned);
        return;
    }
    const bool early = mode == "missing" || mode == "role";
    const bool denied = mode == "deny";
    const bool fallback = early || denied || mode == "readonly";
    const bool malformed = mode == "lost" || mode == "zero" || mode == "partial";
    const bool rolled = mode == "readonly" || mode == "wrong-va";
    const bool submitted = mode == "timeout" || mode == "fault";
    const bool success = fallback || mode == "free" || submitted;
    CHECK(early || denied || malformed || rolled || success || mode == "map-free");
    auto m = std::make_shared<Pages>(2);
    auto s = std::make_shared<Stats>();
    @autoreleasepool {
        auto d = open(s, mode);
        auto b = [d newBufferWithBytesNoCopy:m->base length:m->bytes options:0
                deallocator:fallback ? ^(void *p, NSUInteger n) { m->finish(p, n); }
                                     : ^(void *, NSUInteger) { std::abort(); }];
        CHECK(bool(b) == success);
        CHECK(s->imports == unsigned(!early) && s->mapped == unsigned(!early && !denied && !malformed));
        if (fallback) CHECK(b.contents == m->base && b.length == m->bytes && s->events.allocations == 1);
        if (submitted) {
            auto queue = [d newCommandQueue];
            auto cmd = [queue commandBuffer];
            auto out = [d newBufferWithLength:page options:0];
            auto blit = [cmd blitCommandEncoder];
            [blit copyFromBuffer:b sourceOffset:0 toBuffer:out destinationOffset:0 size:page];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error);
        }
    }
    if (fallback) {
        m->verify();
        CHECK(s->events.frees == 1);
    }
    CHECK(s->freed == unsigned(rolled));
    auto second = std::make_shared<Stats>();
    auto other = open(second);
    auto clean = [other newBufferWithBytesNoCopy:m->base length:m->bytes options:0 deallocator:nil];
    CHECK(bool(clean) == (early || denied || rolled));
    CHECK(second->imports == unsigned(bool(clean)));
}

void staleHostVaDetach()
{
    auto blitCopy = [](xMetalCommandQueue *queue, xMetalBuffer *src, xMetalBuffer *dst, size_t bytes) {
        auto cmd = [queue commandBuffer];
        auto enc = [cmd blitCommandEncoder];
        [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:bytes];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd;
    };

    for (const std::string &mode : {"role", "role-async"})
    for (bool withDeallocator : {false, true}) {
        auto counters = std::make_shared<Stats>();
        Transport *ch = nullptr;
        auto returned = std::make_shared<std::atomic<unsigned>>(0);
        dispatch_semaphore_t deallocDone = dispatch_semaphore_create(0);
        auto roReturned = std::make_shared<std::atomic<unsigned>>(0);
        dispatch_semaphore_t roDeallocDone = dispatch_semaphore_create(0);

        auto *raw = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        auto *roRaw = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(raw != MAP_FAILED && roRaw != MAP_FAILED);
        std::memset(raw, 0x5a, page);
        std::memset(roRaw, 0x2d, page);
        CHECK(!mprotect(roRaw, page, PROT_READ));

        @autoreleasepool {
            auto d = open(counters, mode, &ch);
            auto queue = [d newCommandQueue];
            void *expectedRaw = raw;
            void *expectedRo = roRaw;
            void (^rawDealloc)(void *, NSUInteger) = nil;
            void (^roDealloc)(void *, NSUInteger) = nil;
            if (withDeallocator) {
                rawDealloc = ^(void *p, NSUInteger n) {
                    CHECK(p == expectedRaw && n == page && returned->fetch_add(1) == 0);
                    dispatch_semaphore_signal(deallocDone);
                };
                roDealloc = ^(void *p, NSUInteger n) {
                    CHECK(p == expectedRo && n == page && roReturned->fetch_add(1) == 0);
                    dispatch_semaphore_signal(roDeallocDone);
                };
            }
            auto oldBuf = [d newBufferWithBytesNoCopy:raw length:page options:MTLResourceStorageModeShared
                deallocator:rawDealloc];
            auto roBuf = [d newBufferWithBytesNoCopy:roRaw length:page options:MTLResourceStorageModeShared
                deallocator:roDealloc];
            CHECK(oldBuf && roBuf && !counters->imports);

#if defined(XMETAL_FDL)
            auto linDesc = targetDescriptor(64, page / 256);
            linDesc.usage = MTLTextureUsageShaderRead;
            linDesc.storageMode = MTLStorageModeShared;
            auto linTex = [oldBuf newLinearTextureWithDescriptor:linDesc offset:0 bytesPerRow:256 bytesPerImage:page];
            auto roLinTex = [roBuf newLinearTextureWithDescriptor:linDesc offset:0 bytesPerRow:256 bytesPerImage:page];
            CHECK(linTex && roLinTex);
#endif

            // Early munmap + MAP_FIXED reuse at the exact same VA while oldBuf / roBuf remain alive.
            CHECK(!munmap(raw, page));
            void *reused = mmap(raw, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(reused == raw);
            std::memset(reused, 0xc3, page);

            CHECK(!munmap(roRaw, page));
            void *roReused = mmap(roRaw, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(roReused == roRaw);
            std::memset(roReused, 0x88, page);

            // 1. Kernel Session::allocate receiving the reused VA must auto-detach without staged-overlap (0xe00002c6).
            {
                ch->nextMapAddress = reused;
                std::unique_ptr<Buffer> kernelBuf;
                Session::AllocDetail detail{};
                CHECK(!d.session->newBuffer(page, kernelBuf, &detail) && kernelBuf);
                CHECK(!detail.error && !detail.cleanup);
            }

            // 2. Fresh stale VA -> newBufferWithBytesNoCopy:, replaceRegion:withBytes:, copyInlineBytes all succeed.
            auto makeStaleAndReused = [&](uint8_t oldByte, uint8_t newByte, xMetalBuffer *__strong *keepOld) -> uint8_t * {
                auto *p = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
                CHECK(p != MAP_FAILED);
                std::memset(p, oldByte, page);
                auto stale = [d newBufferWithBytesNoCopy:p length:page options:MTLResourceStorageModeShared deallocator:nil];
                CHECK(stale);
                CHECK(!munmap(p, page));
                void *fresh = mmap(p, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
                CHECK(fresh == p);
                std::memset(fresh, newByte, page);
                *keepOld = stale;
                return static_cast<uint8_t *>(fresh);
            };
            {
                xMetalBuffer *stale2 = nil, *stale3 = nil, *stale4 = nil;
                uint8_t *va2 = makeStaleAndReused(0x31, 0x99, &stale2);
                uint8_t *va3 = makeStaleAndReused(0x32, 0x77, &stale3);
                uint8_t *va4 = makeStaleAndReused(0x33, 0x62, &stale4);
                @autoreleasepool {
                    auto rebound = [d newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared deallocator:nil];
                    CHECK(rebound && rebound.contents == va2);

                    auto tex = [d newTextureWithDescriptor:targetDescriptor(16, 16)];
                    CHECK(tex);
                    [tex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:va3 bytesPerRow:64];
                    std::vector<uint8_t> readback(1024, 0);
                    [tex getBytes:readback.data() bytesPerRow:64 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
                    for (uint8_t b : readback) CHECK(b == 0x77);

                    uint8_t snap[64]{};
                    CHECK(copyInlineBytes(*d.session, snap, va4, sizeof(snap)));
                    for (uint8_t b : snap) CHECK(b == 0x62);
                }
                stale2 = nil; stale3 = nil; stale4 = nil;
                CHECK(!munmap(va2, page) && !munmap(va3, page) && !munmap(va4, page));
            }

            // 3. Old detached RW buffer: GPU read returns old snapshot; GPU write stays inside staging BO without corrupting reused VA.
            auto outBuf = [d newBufferWithLength:page options:0];
            auto srcBuf = [d newBufferWithLength:page options:0];
            CHECK(outBuf && srcBuf);
            std::memset(outBuf.contents, 0, page);
            std::memset(srcBuf.contents, 0xdd, page);

            auto readCmd = blitCopy(queue, oldBuf, outBuf, page);
            CHECK(readCmd.status == MTLCommandBufferStatusCompleted && !readCmd.error);
            for (size_t i = 0; i < page; ++i) {
                CHECK(static_cast<const uint8_t *>(outBuf.contents)[i] == 0x5a);
                CHECK(static_cast<const uint8_t *>(reused)[i] == 0xc3);
            }

            auto writeCmd = blitCopy(queue, srcBuf, oldBuf, page);
            CHECK(writeCmd.status == MTLCommandBufferStatusCompleted && !writeCmd.error);
            for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(reused)[i] == 0xc3);

            std::memset(outBuf.contents, 0, page);
            auto readBackCmd = blitCopy(queue, oldBuf, outBuf, page);
            CHECK(readBackCmd.status == MTLCommandBufferStatusCompleted && !readBackCmd.error);
            for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(outBuf.contents)[i] == 0xdd);

            // 4. Old detached PROT_READ buffer: GPU read succeeds (old snapshot), GPU write fails cleanly, reused VA untouched.
            std::memset(outBuf.contents, 0, page);
            auto roReadCmd = blitCopy(queue, roBuf, outBuf, page);
            CHECK(roReadCmd.status == MTLCommandBufferStatusCompleted && !roReadCmd.error);
            for (size_t i = 0; i < page; ++i) {
                CHECK(static_cast<const uint8_t *>(outBuf.contents)[i] == 0x2d);
                CHECK(static_cast<const uint8_t *>(roReused)[i] == 0x88);
            }
            auto roWriteCmd = blitCopy(queue, srcBuf, roBuf, page);
            CHECK(roWriteCmd.status == MTLCommandBufferStatusError && roWriteCmd.error);
            for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(roReused)[i] == 0x88);

#if defined(XMETAL_FDL)
            // 5. Linear textures on detached RW vs PROT_READ buffers never touch the reused VA.
            auto r = MTLRegionMake2D(0, 0, 4, 1);
            uint8_t got[16]{};
            [linTex getBytes:got bytesPerRow:16 fromRegion:r mipmapLevel:0];
            for (uint8_t b : got) CHECK(b == 0xdd);
            uint8_t patch[16];
            std::memset(patch, 0xee, sizeof(patch));
            [linTex replaceRegion:r mipmapLevel:0 withBytes:patch bytesPerRow:16];
            for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(reused)[i] == 0xc3);
            std::memset(got, 0, sizeof(got));
            [linTex getBytes:got bytesPerRow:16 fromRegion:r mipmapLevel:0];
            for (uint8_t b : got) CHECK(b == 0xee);

            std::memset(got, 0, sizeof(got));
            [roLinTex getBytes:got bytesPerRow:16 fromRegion:r mipmapLevel:0];
            for (uint8_t b : got) CHECK(b == 0x2d);
            @try {
                [roLinTex replaceRegion:r mipmapLevel:0 withBytes:patch bytesPerRow:16];
                CHECK(false);
            } @catch (NSException *e) {
                CHECK([e.name isEqualToString:NSInvalidArgumentException]);
            }
            for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(roReused)[i] == 0x88);
#endif
        }

        if (withDeallocator) {
            wait(deallocDone);
            wait(roDeallocDone);
            CHECK(returned->load() == 1 && roReturned->load() == 1);
        }
        CHECK(!munmap(raw, page) && !munmap(roRaw, page));
    }

    // Also verify direct-import hostBytes auto-detach (no surface-overlap / nil buffer / deallocator exact once).
    {
        auto counters = std::make_shared<Stats>();
        Transport *ch = nullptr;
        auto returned = std::make_shared<std::atomic<unsigned>>(0);
        dispatch_semaphore_t deallocDone = dispatch_semaphore_create(0);
        auto *raw = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(raw != MAP_FAILED);
        std::memset(raw, 0x47, page);
        @autoreleasepool {
            auto d = open(counters, "", &ch);
            void *expectedRaw = raw;
            auto directBuf = [d newBufferWithBytesNoCopy:raw length:page options:MTLResourceStorageModeShared
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == expectedRaw && n == page && returned->fetch_add(1) == 0);
                    dispatch_semaphore_signal(deallocDone);
                }];
            CHECK(directBuf && counters->imports == 1);
            CHECK(!munmap(raw, page));
            void *reused = mmap(raw, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(reused == raw);
            std::memset(reused, 0xab, page);
            {
                ch->nextMapAddress = reused;
                std::unique_ptr<Buffer> kernelBuf;
                Session::AllocDetail detail{};
                CHECK(!d.session->newBuffer(page, kernelBuf, &detail) && kernelBuf);
            }
            @autoreleasepool {
                auto freshBuf = [d newBufferWithBytesNoCopy:reused length:page options:MTLResourceStorageModeShared deallocator:nil];
                CHECK(freshBuf && freshBuf.contents == reused);
            }
            uint8_t snap[32]{};
            CHECK(copyInlineBytes(*d.session, snap, reused, sizeof(snap)));
            for (uint8_t b : snap) CHECK(b == 0xab);
        }
        wait(deallocDone);
        CHECK(returned->load() == 1 && counters->freed == 2);
        CHECK(!munmap(raw, page));
    }
    std::puts("PASS boot104 stale hostBytes VA detach (staged/direct, allocate/noCopy/replaceRegion/inline/deallocator)");
}

void vmBoundaryAndCowProtection()
{
    auto counters = std::make_shared<Stats>();
    auto d = open(counters, "role");
    auto queue = [d newCommandQueue];
    auto blitCopy = [&](xMetalBuffer *src, xMetalBuffer *dst, size_t bytes) {
        auto cmd = [queue commandBuffer];
        auto enc = [cmd blitCommandEncoder];
        [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:bytes];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd;
    };

    // 1. Multi-page mprotect split must NOT falsely detach.
    auto probeDev = open(std::make_shared<Stats>(), "role");
    @autoreleasepool {
        auto *m = static_cast<uint8_t *>(mmap(nullptr, 3 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(m != MAP_FAILED);
        std::memset(m, 0x11, 3 * page);
        auto buf = [d newBufferWithBytesNoCopy:m length:3 * page options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(buf);
        CHECK(!mprotect(m + page, page, PROT_READ));
        CHECK(![probeDev newBufferWithBytesNoCopy:m length:page options:0 deallocator:nil]);
        CHECK(![probeDev newBufferWithBytesNoCopy:m + page length:page options:0 deallocator:nil]);
        CHECK(![probeDev newBufferWithBytesNoCopy:m + 2 * page length:page options:0 deallocator:nil]);
        std::memset(m, 0x22, page);
        std::memset(m + 2 * page, 0x33, page);
        auto out = [d newBufferWithLength:3 * page options:0];
        auto cmd = blitCopy(buf, out, 3 * page);
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        const auto *got = static_cast<const uint8_t *>(out.contents);
        for (size_t i = 0; i < page; ++i) {
            CHECK(got[i] == 0x22 && got[page + i] == 0x11 && got[2 * page + i] == 0x33);
        }
        CHECK(!mprotect(m + page, page, PROT_READ | PROT_WRITE));
        auto src = [d newBufferWithLength:3 * page options:0];
        std::memset(src.contents, 0x49, 3 * page);
        auto wr = blitCopy(src, buf, 3 * page);
        CHECK(wr.status == MTLCommandBufferStatusCompleted && !wr.error);
        for (size_t i = 0; i < 3 * page; ++i) CHECK(m[i] == 0x49);
        buf = nil;
        CHECK(!munmap(m, 3 * page));
    }

    // 2. Partial-page munmap MUST detach cleanly.
    @autoreleasepool {
        auto *p = static_cast<uint8_t *>(mmap(nullptr, 2 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(p != MAP_FAILED);
        std::memset(p, 0x44, 2 * page);
        auto buf = [d newBufferWithBytesNoCopy:p length:2 * page options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(buf);
        CHECK(!munmap(p + page, page));
        void *remapped = mmap(p + page, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
        CHECK(remapped == p + page);
        std::memset(remapped, 0x55, page);
        @autoreleasepool {
            auto rebound = [d newBufferWithBytesNoCopy:p + page length:page options:MTLResourceStorageModeShared deallocator:nil];
            CHECK(rebound && rebound.contents == p + page);
        }
        auto out = [d newBufferWithLength:2 * page options:0];
        auto cmd = blitCopy(buf, out, 2 * page);
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
        const auto *got = static_cast<const uint8_t *>(out.contents);
        for (size_t i = 0; i < 2 * page; ++i) CHECK(got[i] == 0x44);
        buf = nil;
        CHECK(!munmap(p, 2 * page));
    }

    // 3. mprotect(PROT_NONE) must NOT falsely detach; restoring RW resumes live sync.
    @autoreleasepool {
        auto *p = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        CHECK(p != MAP_FAILED);
        std::memset(p, 0x66, page);
        auto buf = [d newBufferWithBytesNoCopy:p length:page options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(buf);
        CHECK(!mprotect(p, page, PROT_NONE));
        CHECK(![d newBufferWithBytesNoCopy:p length:page options:0 deallocator:nil]);
        auto out = [d newBufferWithLength:page options:0];
        auto blocked = blitCopy(buf, out, page);
        CHECK(blocked.status == MTLCommandBufferStatusError && blocked.error);
        CHECK(!mprotect(p, page, PROT_READ | PROT_WRITE));
        std::memset(p, 0x77, page);
        auto liveRead = blitCopy(buf, out, page);
        CHECK(liveRead.status == MTLCommandBufferStatusCompleted && !liveRead.error);
        for (size_t i = 0; i < page; ++i) CHECK(static_cast<const uint8_t *>(out.contents)[i] == 0x77);
        auto src = [d newBufferWithLength:page options:0];
        std::memset(src.contents, 0x88, page);
        auto liveWrite = blitCopy(src, buf, page);
        CHECK(liveWrite.status == MTLCommandBufferStatusCompleted && !liveWrite.error);
        for (size_t i = 0; i < page; ++i) CHECK(p[i] == 0x88);
        buf = nil;
        CHECK(!munmap(p, page));
    }

    // 4. SM_COW writable mapping write must NOT falsely detach (both partial and full COW).
    @autoreleasepool {
        char path[] = "/tmp/xmetal_cow_XXXXXX";
        int fd = mkstemp(path);
        CHECK(fd >= 0);
        CHECK(!unlink(path));
        std::vector<uint8_t> seed(2 * page, 0x2a);
        CHECK(write(fd, seed.data(), seed.size()) == ssize_t(seed.size()));
        auto *cow = static_cast<uint8_t *>(mmap(nullptr, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0));
        CHECK(!close(fd) && cow != MAP_FAILED);
        auto buf = [d newBufferWithBytesNoCopy:cow length:2 * page options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(buf);
        auto out = [d newBufferWithLength:2 * page options:0];

        // Partial COW (page 0 only)
        std::memset(cow, 0x3b, page);
        CHECK(![probeDev newBufferWithBytesNoCopy:cow length:page options:0 deallocator:nil]);
        auto c1 = blitCopy(buf, out, 2 * page);
        CHECK(c1.status == MTLCommandBufferStatusCompleted && !c1.error);
        for (size_t i = 0; i < page; ++i) {
            CHECK(static_cast<const uint8_t *>(out.contents)[i] == 0x3b);
            CHECK(static_cast<const uint8_t *>(out.contents)[page + i] == 0x2a);
        }

        // Full COW (both pages)
        std::memset(cow + page, 0x4c, page);
        CHECK(![probeDev newBufferWithBytesNoCopy:cow length:2 * page options:0 deallocator:nil]);
        auto c2 = blitCopy(buf, out, 2 * page);
        CHECK(c2.status == MTLCommandBufferStatusCompleted && !c2.error);
        for (size_t i = 0; i < page; ++i) {
            CHECK(static_cast<const uint8_t *>(out.contents)[i] == 0x3b);
            CHECK(static_cast<const uint8_t *>(out.contents)[page + i] == 0x4c);
        }

        // GPU writeback still reaches the live COW mapping.
        auto src = [d newBufferWithLength:2 * page options:0];
        std::memset(src.contents, 0x5d, 2 * page);
        auto c3 = blitCopy(src, buf, 2 * page);
        CHECK(c3.status == MTLCommandBufferStatusCompleted && !c3.error);
        for (size_t i = 0; i < 2 * page; ++i) CHECK(cow[i] == 0x5d);

        // Actual munmap + MAP_FIXED anon remap DOES detach the COW claim.
        CHECK(!munmap(cow, 2 * page));
        void *fresh = mmap(cow, 2 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
        CHECK(fresh == cow);
        @autoreleasepool {
            auto rebound = [d newBufferWithBytesNoCopy:fresh length:2 * page options:MTLResourceStorageModeShared deallocator:nil];
            CHECK(rebound && rebound.contents == fresh);
        }
        buf = nil;
        CHECK(!munmap(fresh, 2 * page));
    }
    std::puts("PASS multi-page mprotect split, partial munmap, PROT_NONE restore, and SM_COW write protection");
}

void staleDetachConcurrentRace()
{
    struct Holder {
        xMetalBuffer *buf = nil;
    };
    for (unsigned round = 0; round < 16; ++round) {
        // Phase A: concurrent release (~Claim) vs Claim::reserve vs copyInlineBytes vs replaceRegion vs unrelated claims.
        {
            auto *p = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
            CHECK(p != MAP_FAILED);
            std::memset(p, 0xaa, page);
            auto returned = std::make_shared<std::atomic<unsigned>>(0);
            dispatch_semaphore_t deallocDone = dispatch_semaphore_create(0);
            auto holder = std::make_shared<Holder>();
            auto dev0 = open(std::make_shared<Stats>(), round & 1 ? "role-async" : "role");
            @autoreleasepool {
                void *expectedPtr = p;
                holder->buf = [dev0 newBufferWithBytesNoCopy:p length:page options:MTLResourceStorageModeShared
                    deallocator:^(void *ptr, NSUInteger n) {
                        CHECK(ptr == expectedPtr && n == page && returned->fetch_add(1) == 0);
                        dispatch_semaphore_signal(deallocDone);
                    }];
                CHECK(holder->buf);
            }
            CHECK(!munmap(p, page));
            void *reused = mmap(p, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(reused == p);
            std::memset(reused, 0xbb, page);

            constexpr size_t workerCount = 6;
            std::atomic<size_t> ready{0}, winners{0}, contendersDone{0};
            std::array<std::thread, workerCount> workers;
            for (size_t id = 0; id < workerCount; ++id) {
                workers[id] = std::thread([&, id] {
                    @autoreleasepool {
                        auto d = open(std::make_shared<Stats>(), (id & 1) ? "role-async" : "role");
                        auto tex = (id == 4) ? [d newTextureWithDescriptor:targetDescriptor(16, 16)] : nil;
                        uint8_t *own = nullptr;
                        if (id == 5) {
                            own = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
                            CHECK(own != MAP_FAILED);
                        }
                        ++ready;
                        while (ready.load(std::memory_order_acquire) != workerCount) std::this_thread::yield();
                        if (id == 0) {
                            holder->buf = nil;
                        } else if (id == 1 || id == 2) {
                            auto b = [d newBufferWithBytesNoCopy:reused length:page options:MTLResourceStorageModeShared deallocator:nil];
                            if (b) {
                                ++winners;
                                CHECK(b.contents == reused);
                            }
                            ++contendersDone;
                            while (contendersDone.load(std::memory_order_acquire) != 2) std::this_thread::yield();
                        } else if (id == 3) {
                            uint8_t snap[64]{};
                            if (copyInlineBytes(*d.session, snap, reused, sizeof(snap))) {
                                for (uint8_t b : snap) CHECK(b == 0xbb);
                            }
                        } else if (id == 4) {
                            @try {
                                [tex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:reused bytesPerRow:64];
                            } @catch (NSException *e) {
                                CHECK([e.name isEqualToString:NSInvalidArgumentException]);
                            }
                        } else {
                            for (unsigned k = 0; k < 4; ++k) @autoreleasepool {
                                auto b = [d newBufferWithBytesNoCopy:own length:page options:MTLResourceStorageModeShared deallocator:nil];
                                CHECK(b);
                            }
                        }
                        if (own) CHECK(!munmap(own, page));
                    }
                });
            }
            for (auto &w : workers) w.join();
            CHECK(winners.load() <= 1);
            wait(deallocDone);
            CHECK(returned->load() == 1);
            CHECK(!munmap(reused, page));
        }

        // Phase B: concurrent GPU transfer on stale buffer vs cross-device Claim::reserve + copyInlineBytes.
        {
            auto *p = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
            CHECK(p != MAP_FAILED);
            std::memset(p, 0x6d, page);
            auto dev0 = open(std::make_shared<Stats>(), "role-async");
            auto queue0 = [dev0 newCommandQueue];
            auto out0 = [dev0 newBufferWithLength:page options:0];
            auto stale = [dev0 newBufferWithBytesNoCopy:p length:page options:MTLResourceStorageModeShared deallocator:nil];
            CHECK(stale && out0);
            CHECK(!munmap(p, page));
            void *reused = mmap(p, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(reused == p);
            std::memset(reused, 0xcc, page);

            constexpr size_t workerCount = 3;
            std::atomic<size_t> ready{0};
            std::array<std::thread, workerCount> workers;
            for (size_t id = 0; id < workerCount; ++id) {
                workers[id] = std::thread([&, id] {
                    @autoreleasepool {
                        auto d = (id == 0) ? nil : open(std::make_shared<Stats>(), "role-async");
                        ++ready;
                        while (ready.load(std::memory_order_acquire) != workerCount) std::this_thread::yield();
                        if (id == 0) {
                            auto cmd = [queue0 commandBuffer];
                            auto enc = [cmd blitCommandEncoder];
                            [enc copyFromBuffer:stale sourceOffset:0 toBuffer:out0 destinationOffset:0 size:page];
                            [enc endEncoding];
                            [cmd commit];
                            [cmd waitUntilCompleted];
                            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                        } else if (id == 1) {
                            auto b = [d newBufferWithBytesNoCopy:reused length:page options:MTLResourceStorageModeShared deallocator:nil];
                            CHECK(b && b.contents == reused);
                        } else {
                            uint8_t snap[64]{};
                            if (copyInlineBytes(*d.session, snap, reused, sizeof(snap))) {
                                for (uint8_t b : snap) CHECK(b == 0xcc);
                            }
                        }
                    }
                });
            }
            for (auto &w : workers) w.join();
            for (size_t i = 0; i < page; ++i) {
                CHECK(static_cast<const uint8_t *>(out0.contents)[i] == 0x6d);
                CHECK(static_cast<const uint8_t *>(reused)[i] == 0xcc);
            }
            stale = nil;
            CHECK(!munmap(reused, page));
        }
    }
    std::puts("PASS concurrent multi-device stale-VA detach, reclaim, GPU sync and teardown race");
}

void stagedIOSurfaceWritebackBeforeScheduled()
{
    struct Case {
        const char *mode;
        bool blocked;
        bool halfFloat;
    };
    const Case cases[] = {
        {"role-async", false, false},
        {"role-async", false, true},
        {"role-async-block", true, false},
        {"role-async-block", true, true},
    };
    for (const auto &c : cases) {
        const size_t width = 64, height = c.halfFloat ? 66 : 64;
        const size_t pixelBytes = c.halfFloat ? 8 : 4;
        const size_t rowBytes = width * pixelBytes;
        const size_t allocBytes = rowBytes * height;
        const uint32_t fourcc = c.halfFloat ? 0x52476841u : 0x42475241u;
        const uint32_t cache = c.halfFloat ? kIOMapRealTimeCache : kIOSurfaceMapDefaultCache;
        IOSurfaceRef surface = makeImage(width, height, rowBytes, allocBytes, 0, fourcc, false, false, pixelBytes, cache);
        CHECK(surface && IOSurfaceGetAllocSize(surface) == allocBytes);

        const uint8_t oldPattern = 0x22;
        const uint8_t newPattern = 0x9b;
        CHECK(!IOSurfaceLock(surface, 0, nullptr));
        std::memset(IOSurfaceGetBaseAddress(surface), oldPattern, allocBytes);
        CHECK(!IOSurfaceUnlock(surface, 0, nullptr));

        auto counters = std::make_shared<Stats>();
        auto scheduledVerified = std::make_shared<std::atomic<bool>>(false);
        dispatch_semaphore_t scheduledDone = dispatch_semaphore_create(0);

        @autoreleasepool {
            auto d = open(counters, c.mode);
            CHECK(d.session->concurrentWait());
            auto desc = targetDescriptor(width, height);
            desc.pixelFormat = c.halfFloat ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
            desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto dst = [d newTextureWithDescriptor:desc iosurface:surface plane:0];
            CHECK(dst && dst.iosurface == surface && !counters->imports && counters->events.allocations == 1);

            auto src = [d newTextureWithDescriptor:desc];
            CHECK(src && src.backing->contents());
            std::memset(src.backing->contents(), newPattern, allocBytes);

            auto queue = [d newCommandQueue];
            auto cmd = [queue commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:src toTexture:dst];
            [blit endEncoding];
            [cmd addScheduledHandler:^(xMetalCommandBuffer *cb) {
                CHECK(cb.status >= MTLCommandBufferStatusScheduled && cb.submittedFence != 0);
                CHECK(!IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr));
                const auto *pixels = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(surface));
                for (size_t i = 0; i < allocBytes; ++i) CHECK(pixels[i] == newPattern);
                CHECK(!IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr));
                scheduledVerified->store(true, std::memory_order_release);
                dispatch_semaphore_signal(scheduledDone);
            }];
            [cmd commit];
            if (c.blocked) {
                wait(counters->entered);
                // Follow an unpublished display surface with an ordinary
                // command. Its callback must remain behind the older frame.
                auto next=[queue commandBuffer];
                [next addScheduledHandler:^(xMetalCommandBuffer *) {
                    CHECK(scheduledVerified->load(std::memory_order_acquire));
                }];
                CHECK([next commitAndWaitUntilSubmitted]);
                // While the GPU fence is still unretired, scheduledHandler must NOT have fired yet.
                CHECK(dispatch_semaphore_wait(scheduledDone, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_MSEC)) != 0);
                CHECK(!scheduledVerified->load(std::memory_order_acquire));
                CHECK(!IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr));
                const auto *pixels = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(surface));
                for (size_t i = 0; i < allocBytes; ++i) CHECK(pixels[i] == oldPattern);
                CHECK(!IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr));
                dispatch_semaphore_signal(counters->release);
                [next waitUntilCompleted];
                CHECK(!next.error);
            }
            wait(scheduledDone);
            [cmd waitUntilCompleted];
            CHECK(scheduledVerified->load(std::memory_order_acquire));
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence == 1);
        }
        CHECK(!IOSurfaceGetUseCount(surface) && counters->events.frees == counters->events.allocations);
        CFRelease(surface);
    }
    std::puts("PASS staged IOSurface writeback completes before scheduledHandler (BGRA & RGhA, role-async & blocked)");
}

void subpageHeapAndUncachedNoCopy()
{
    // 1. Sub-page malloc(100) / unaligned slices with Default/Tracked/Untracked/WriteCombined options,
    //    coexisting on the same OS page, with GPU read/write, linear texture access and deallocator.
    {
        auto counters = std::make_shared<Stats>();
        auto &s = *counters;
        auto sharedPage = std::make_shared<Pages>(1);
        std::memset(sharedPage->base, 0x55, sharedPage->bytes);
        auto *heapA = static_cast<uint8_t *>(std::malloc(100));
        auto *heapB = static_cast<uint8_t *>(std::malloc(256));
        CHECK(heapA && heapB);
        for (size_t i = 0; i < 100; ++i) heapA[i] = uint8_t(0x20 + i);
        for (size_t i = 0; i < 256; ++i) heapB[i] = uint8_t(0xa0 ^ i);
        auto freedA = std::make_shared<std::atomic<unsigned>>(0);
        auto freedB = std::make_shared<std::atomic<unsigned>>(0);
        auto freedS1 = std::make_shared<std::atomic<unsigned>>(0);
        auto freedS2 = std::make_shared<std::atomic<unsigned>>(0);
        dispatch_semaphore_t semA = dispatch_semaphore_create(0);
        dispatch_semaphore_t semB = dispatch_semaphore_create(0);
        dispatch_semaphore_t semS1 = dispatch_semaphore_create(0);
        dispatch_semaphore_t semS2 = dispatch_semaphore_create(0);
        uint8_t *slice1 = sharedPage->base + 17;
        uint8_t *slice2 = sharedPage->base + 160;
        for (size_t i = 0; i < 100; ++i) {
            slice1[i] = uint8_t(0x11 + i);
            slice2[i] = uint8_t(0x70 + i);
        }
        @autoreleasepool {
            auto d = open(counters);
            auto queue = [d newCommandQueue];
            const MTLResourceOptions optA = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
            const MTLResourceOptions optB = MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                            MTLResourceHazardTrackingModeUntracked;
            const MTLResourceOptions optS1 = MTLResourceStorageModeShared;
            const MTLResourceOptions optS2 = MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined;
            auto bufA = [d newBufferWithBytesNoCopy:heapA length:100 options:optA
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == heapA && n == 100 && freedA->fetch_add(1) == 0);
                    dispatch_semaphore_signal(semA);
                }];
            auto bufB = [d newBufferWithBytesNoCopy:heapB length:256 options:optB
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == heapB && n == 256 && freedB->fetch_add(1) == 0);
                    dispatch_semaphore_signal(semB);
                }];
            auto bufS1 = [d newBufferWithBytesNoCopy:slice1 length:100 options:optS1
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == slice1 && n == 100 && freedS1->fetch_add(1) == 0);
                    dispatch_semaphore_signal(semS1);
                }];
            auto bufS2 = [d newBufferWithBytesNoCopy:slice2 length:100 options:optS2
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == slice2 && n == 100 && freedS2->fetch_add(1) == 0);
                    dispatch_semaphore_signal(semS2);
                }];
            CHECK(bufA && bufB && bufS1 && bufS2 && !s.imports);
            CHECK(bufA.contents == heapA && bufA.length == 100 &&
                  bufA.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
                  bufA.cpuCacheMode == MTLCPUCacheModeDefaultCache);
            CHECK(bufB.contents == heapB && bufB.length == 256 &&
                  bufB.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
                  bufB.cpuCacheMode == MTLCPUCacheModeWriteCombined);
            CHECK(bufS1.contents == slice1 && bufS1.length == 100 &&
                  bufS1.hazardTrackingMode == MTLHazardTrackingModeTracked);
            CHECK(bufS2.contents == slice2 && bufS2.length == 100 &&
                  bufS2.cpuCacheMode == MTLCPUCacheModeWriteCombined);
            // Cross-device overlapping sub-page slices stay rejected; same-device overlap succeeds.
            auto otherDev = open(std::make_shared<Stats>());
            CHECK(![otherDev newBufferWithBytesNoCopy:slice1 + 50 length:20 options:0 deallocator:nil]);
            @autoreleasepool {
                auto overlapSub = [d newBufferWithBytesNoCopy:slice1 + 50 length:20 options:0 deallocator:nil];
                CHECK(overlapSub && overlapSub.contents == slice1 + 50 && overlapSub.length == 20);
            }

            // Blit from heapA (96B) into slice1 (96B); verify slice1 tail & slice2 on same OS page untouched.
            auto cmd = [queue commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:bufA sourceOffset:0 toBuffer:bufS1 destinationOffset:0 size:96];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            CHECK(!std::memcmp(slice1, heapA, 96));
            for (size_t i = 96; i < 100; ++i) CHECK(slice1[i] == uint8_t(0x11 + i));
            for (size_t i = 0; i < 100; ++i) CHECK(slice2[i] == uint8_t(0x70 + i));
            for (size_t i = 0; i < 17; ++i) CHECK(sharedPage->base[i] == 0x55);

#if defined(XMETAL_FDL)
            // Linear texture view over sub-page staged buffer (mapping.bytes=4096 > logical length=256).
            auto *texMem = static_cast<uint8_t *>(std::malloc(256));
            CHECK(texMem);
            for (size_t i = 0; i < 256; ++i) texMem[i] = uint8_t(i);
            auto texBuf = [d newBufferWithBytesNoCopy:texMem length:256
                options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked
                deallocator:^(void *p, NSUInteger n) { CHECK(p == texMem && n == 256); std::free(p); }];
            CHECK(texBuf && !s.imports);
            auto td = targetDescriptor(16, 4);
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModeShared;
            td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            auto lin = [texBuf newTextureWithDescriptor:td offset:0 bytesPerRow:64];
            CHECK(lin && lin.buffer == texBuf);
            uint32_t gotPixel = 0, patchPixel = 0xdeadbeefu;
            auto r = MTLRegionMake2D(15, 3, 1, 1);
            [lin getBytes:&gotPixel bytesPerRow:4 fromRegion:r mipmapLevel:0];
            CHECK(!std::memcmp(&gotPixel, texMem + 252, 4));
            [lin replaceRegion:r mipmapLevel:0 withBytes:&patchPixel bytesPerRow:4];
            CHECK(!std::memcmp(texMem + 252, &patchPixel, 4));
#endif
        }
        wait(semA); wait(semB); wait(semS1); wait(semS2);
        CHECK(freedA->load() == 1 && freedB->load() == 1 && freedS1->load() == 1 && freedS2->load() == 1);
        std::free(heapA);
        std::free(heapB);
        CHECK(s.events.frees == s.events.allocations);
    }

    // 2. An uncached GPU mapping does not grant host snapshot access.
    for (const bool roleMode : {false, true}) {
        auto source = std::make_shared<Pages>(2), scanout = std::make_shared<Pages>(2);
        for (size_t i = 0; i < source->bytes; ++i) source->base[i] = uint8_t((i * 29 + 5) & 0xffu);
        std::memset(scanout->base, 0, scanout->bytes);
        auto counters = std::make_shared<Stats>();
        auto &s = *counters;
        const std::string mode = roleMode ? "role-uncached" : "uncached";
        const MTLResourceOptions opts = roleMode ?
            (MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined) : MTLResourceStorageModeShared;
        @autoreleasepool {
            auto d = open(counters, mode);
            auto queue = [d newCommandQueue];
            auto src = [d newBufferWithBytesNoCopy:source->base length:source->bytes options:opts
                deallocator:^(void *p, NSUInteger n) { source->finish(p, n); }];
            auto dst = [d newBufferWithBytesNoCopy:scanout->base length:scanout->bytes options:opts
                deallocator:^(void *p, NSUInteger n) { scanout->finish(p, n); }];
            CHECK(src && dst && src.contents == source->base && dst.contents == scanout->base);
            CHECK(!src.backing->contents() && !dst.backing->contents());
            Session::Batch batch(*d.session);
            uint32_t snapshot = 0;
            CHECK(!batch.readIndirect(src.backing, 0, snapshot) && !snapshot);
            CHECK(s.imports == 2 && s.uncachedMapped == 2 && s.mapped == (roleMode ? 0u : 2u) &&
                  !s.events.allocations);
            auto cmd = [queue commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:source->bytes];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            CHECK(!std::memcmp(scanout->base, source->base, source->bytes));
        }
        source->verify();
        scanout->verify();
        CHECK(s.freed == 2 && s.events.frees == s.events.allocations);
    }
    std::puts("PASS sub-page malloc(100) staged NoCopy (Untracked/WC/same-page/linear view) + zero-copy RequireUncached");
}

// CA can keep its backing image registered as a no-copy MTLBuffer while
// supplying part of the same CPU allocation to replaceRegion on another
// texture. The upload reads a snapshot, not the staging BO or its page tail.
void textureUploadFromNoCopy()
{
    for (const char *mode : {"", "role-uncached"}) {
        auto stats = std::make_shared<Stats>(), foreign = std::make_shared<Stats>();
        auto src = std::make_shared<Pages>(1);
        auto *base = src->base;
        const auto region = MTLRegionMake2D(0,0,16,16);
        constexpr size_t row = 80, visible = 64, span = row * 15 + visible;
        auto *data = base + page - span;
        std::memset(base, 0xf5, page);
        for (size_t y=0;y<16;++y) std::memset(data + y*row, 0x40 + y, visible);
        @autoreleasepool {
            auto d = open(stats,mode);
            auto other = open(foreign,mode);
            auto b = [d newBufferWithBytesNoCopy:base length:page options:MTLResourceStorageModeShared
                deallocator:^(void *ptr, NSUInteger n) { src->finish(ptr, n); }];
            auto t = [d newTextureWithDescriptor:targetDescriptor(16,16)];
            auto unrelated = [other newTextureWithDescriptor:targetDescriptor(16,16)];
            CHECK(t && b && unrelated && b.contents==base && stats->imports == unsigned(!*mode));
            const auto reject = [&](xMetalTexture *to, void *ptr, bool readback) {
                @try {
                    if (readback) [to getBytes:ptr bytesPerRow:row fromRegion:region mipmapLevel:0];
                    else [to replaceRegion:region mipmapLevel:0 withBytes:ptr bytesPerRow:row];
                }
                @catch (NSException *e) {
                    CHECK([e.name isEqualToString:NSInvalidArgumentException]);
                    return;
                }
                CHECK(false);
            };
            [t replaceRegion:region mipmapLevel:0 slice:0 withBytes:data bytesPerRow:row bytesPerImage:0];
            reject(t, data+1, false);  // logical end plus one
            reject(t, data, true);     // an upload is not a writable alias
            reject(unrelated, data, false);
            if (*mode) {
                auto *gpu = b.backing->contents();
                CHECK(gpu && gpu!=base);
                reject(t,gpu,false);
            }
            std::memset(base,0x17,page);
            std::array<uint8_t,visible*16> result{};
            [t getBytes:result.data() bytesPerRow:visible fromRegion:region mipmapLevel:0];
            for (size_t i=0;i<result.size();++i) CHECK(result[i] == 0x40 + i/visible);
            CHECK(!stats->events.submissions && !src->returned && b.contents==base);
        }
        src->verify();
        CHECK(stats->imports == stats->freed && stats->events.allocations == stats->events.frees);
    }
    std::puts("PASS no-copy texture upload, direct/staged, exact rows, foreign device, padding and alias rejection");
}

void noCopySnapshots()
{
    for (bool writer : {false,true}) {
        auto pages = std::make_shared<Pages>(1);
        auto stats = std::make_shared<Stats>();
        @autoreleasepool {
            auto d = open(stats,"role-async");
            auto imported = [d newBufferWithBytesNoCopy:pages->base length:page options:0
                deallocator:^(void *p, NSUInteger n) { pages->finish(p,n); }];
            auto owned = [d newBufferWithLength:64 options:0];
            CHECK(imported && owned && imported.backing->contents() != pages->base);
            auto src = writer ? owned : imported;
            auto dst = writer ? imported : owned;
            std::memset(src.contents,0x65,64);
            Session::Batch submit(*d.session), read(*d.session);
            Session::Ticket ticket;
            const Copy c{src.backing,0,dst.backing,0,64};
            CHECK(!submit.blit(&c,1) && !submit.submit(1000000000,ticket));
            CHECK(!stats->events.waits);
            uint32_t arg = 0;
            CHECK(read.readBuildInput(src.backing,0,&arg,4) && arg == 0x65656565);
            CHECK(stats->events.waits == 1);
            Completion done;
            CHECK(!d.session->retire(ticket,done) && done.retired);
            CHECK(!std::memcmp(src.contents,dst.contents,64));
        }
        pages->verify();
    }
    std::puts("PASS staged no-copy reads and possible imported writer retirement");
}

void noCopyHostAccess()
{
    // The compositor has no coherent RW imports. The transport would
    // accept an uncached probe even for ordinary pages in this test.
    // Exercise the same DefaultCache entry in both cases.
    for (bool deviceMapping : {false, true}) {
        auto in = std::make_shared<Pages>(1, deviceMapping ? VM_MAKE_TAG(VM_MEMORY_IOKIT) : -1);
        auto stats = std::make_shared<Stats>();
        @autoreleasepool {
            auto d = open(stats, "role-uncached");
            auto b = [d newBufferWithBytesNoCopy:in->base length:page options:MTLResourceStorageModeShared
                deallocator:^(void *p, NSUInteger n) { in->finish(p, n); }];
            CHECK(b && b.contents == in->base && b.cpuCacheMode == MTLCPUCacheModeDefaultCache);
            CHECK(stats->imports == unsigned(deviceMapping) && stats->uncachedMapped == unsigned(deviceMapping) &&
                  !stats->mapped && stats->events.allocations == unsigned(!deviceMapping));
            CHECK(bool(b.backing->contents()) == !deviceMapping);
            const uint32_t value = 0x36584712;
            std::memcpy(in->base + page - 4, &value, 4);
            Session::Batch batch(*d.session);
            uint32_t got = 0;
            CHECK(batch.readIndirect(b.backing, page - 4, got) == !deviceMapping);
            CHECK(got == (deviceMapping ? 0 : value));
            got = 0;
            CHECK(batch.readBuildInput(b.backing, page - 4, &got, 4) == !deviceMapping);
            CHECK(got == (deviceMapping ? 0 : value));
            CHECK(!batch.readIndirect(b.backing, page, got));
            auto dst = [d newBufferWithLength:4 options:0];
            auto cmd = [[d newCommandQueue] commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:b sourceOffset:page-4 toBuffer:dst destinationOffset:0 size:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
            CHECK(!std::memcmp(dst.contents, &value, 4));
#if defined(XMETAL_FDL)
            auto td = targetDescriptor(64, page / 256);
            td.usage = MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModeShared;
            auto t = [b newTextureWithDescriptor:td offset:0 bytesPerRow:256];
            CHECK(t);
            const auto last = MTLRegionMake2D(63, page / 256 - 1, 1, 1);
            uint32_t changed = 0x88123456;
            got = 0;
            @try {
                [t getBytes:&got bytesPerRow:4 fromRegion:last mipmapLevel:0];
                CHECK(!deviceMapping && got == value);
            } @catch (NSException *e) {
                CHECK(deviceMapping && !got && [e.name isEqualToString:NSInvalidArgumentException]);
            }
            @try {
                [t replaceRegion:last mipmapLevel:0 withBytes:&changed bytesPerRow:4];
                CHECK(!deviceMapping);
            } @catch (NSException *e) {
                CHECK(deviceMapping && [e.name isEqualToString:NSInvalidArgumentException]);
            }
            CHECK(!std::memcmp(in->base + page - 4, deviceMapping ? &value : &changed, 4));
#endif
            CHECK(!mprotect(in->base, page, PROT_NONE));
            CHECK(!batch.readIndirect(b.backing, 0, got));
            CHECK(!mprotect(in->base, page, PROT_READ | PROT_WRITE));
        }
        in->verify();
        CHECK(stats->freed == stats->imports && stats->events.frees == stats->events.allocations);
    }
    // A later protection increase does not widen the capability captured
    // when the caller handed in a read-only mapping.
    {
        auto in = std::make_shared<Pages>(1);
        auto stats = std::make_shared<Stats>();
        const uint32_t marker = 0x72521490;
        std::memcpy(in->base, &marker, sizeof(marker));
        CHECK(!mprotect(in->base, page, PROT_READ));
        @autoreleasepool {
            auto d = open(stats, "role-uncached");
            auto b = [d newBufferWithBytesNoCopy:in->base length:page options:0
                deallocator:^(void *p, NSUInteger n) { in->finish(p, n); }];
            CHECK(b && !stats->imports && !stats->events.submissions);
            Session::Batch batch(*d.session);
            uint32_t got = 0;
            CHECK(batch.readIndirect(b.backing, 0, got) && got == marker);
            CHECK(!mprotect(in->base, page, PROT_READ | PROT_WRITE));
            auto src = [d newBufferWithLength:4 options:0];
            std::memset(src.contents, 0x33, 4);
            auto cmd = [[d newCommandQueue] commandBuffer];
            auto enc = [cmd blitCommandEncoder];
            [enc copyFromBuffer:src sourceOffset:0 toBuffer:b destinationOffset:0 size:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence && cmd.error);
            CHECK(!stats->events.submissions && !std::memcmp(in->base, &marker, sizeof(marker)));
        }
        in->verify();
    }
    // A partial I/O mapping cannot be staged, and a refused uncached
    // mapping must be freed without ever copying or adopting its bytes.
    auto tagged = std::make_shared<Pages>(1, VM_MAKE_TAG(VM_MEMORY_IOKIT));
    auto refused = std::make_shared<Stats>();
    auto d = open(refused, "role");
    for (size_t bytes : {page - 4, page})
        CHECK(![d newBufferWithBytesNoCopy:tagged->base length:bytes options:0
            deallocator:^(void *, NSUInteger) { std::abort(); }]);
    CHECK(refused->imports == 1 && refused->uncachedMapped == 1 && refused->freed == 1 &&
          !refused->events.allocations && !refused->events.submissions);
    std::puts("PASS compositor DefaultCache NoCopy, private VM snapshots, GPU-only uncached and no staging of I/O mappings");
}

void dualVaStagedBackingOverlap()
{
    auto *va1 = static_cast<uint8_t *>(mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
    CHECK(va1 != MAP_FAILED && !(uintptr_t(va1) % page));
    std::memset(va1, 0x5a, page);

    mach_vm_address_t remapAddr = 0;
    vm_prot_t curProt = 0, maxProt = 0;
    CHECK(mach_vm_remap(mach_task_self(), &remapAddr, page, 0, VM_FLAGS_ANYWHERE,
                        mach_task_self(), reinterpret_cast<mach_vm_address_t>(va1), FALSE,
                        &curProt, &maxProt, VM_INHERIT_NONE) == KERN_SUCCESS);
    auto *va2 = reinterpret_cast<uint8_t *>(remapAddr);
    CHECK(va2 && va2 != va1 && !(uintptr_t(va2) % page));
    va1[0] = 0xa5;
    CHECK(va2[0] == 0xa5);

    // 1. Same-session & cross-session overlapping dual-VA alias must be rejected for staged claims.
    {
        auto s1 = std::make_shared<Stats>();
        auto s2 = std::make_shared<Stats>();
        auto sDirect = std::make_shared<Stats>();
        @autoreleasepool {
            auto d1 = open(s1, "role");
            auto d2 = open(s2, "role");
            auto dDirect = open(sDirect, "");
            auto b1 = [d1 newBufferWithBytesNoCopy:va1 length:page options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(b1 && !s1->imports && s1->events.allocations == 1);
            CHECK(![d1 newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(![d1 newBufferWithBytesNoCopy:va2 + 16 length:32 options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(![d2 newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(![dDirect newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(!s2->events.allocations && !sDirect->imports);
        }
        CHECK(s1->events.frees == s1->events.allocations);
    }

    // 2. Direct-imported owner blocks overlapping staged dual-VA alias across sessions.
    {
        auto sDirect = std::make_shared<Stats>();
        auto sStaged = std::make_shared<Stats>();
        @autoreleasepool {
            auto dDirect = open(sDirect, "");
            auto dStaged = open(sStaged, "role");
            auto bDirect = [dDirect newBufferWithBytesNoCopy:va1 length:page options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(bDirect && sDirect->imports == 1);
            CHECK(![dStaged newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(!sStaged->events.allocations);
        }
        CHECK(sDirect->freed == 1);
    }

    // 3. Partial sub-page overlap rejected across dual-VA; disjoint slices on the same VM object succeed
    //    and preserve independent staged writebacks without clobbering each other.
    {
        std::memset(va1, 0x33, page);
        auto s1 = std::make_shared<Stats>();
        auto s2 = std::make_shared<Stats>();
        @autoreleasepool {
            auto d1 = open(s1, "role");
            auto d2 = open(s2, "role");
            auto sliceA = [d1 newBufferWithBytesNoCopy:va1 length:64 options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(sliceA && !s1->imports);
            CHECK(![d1 newBufferWithBytesNoCopy:va2 + 32 length:64 options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            CHECK(![d2 newBufferWithBytesNoCopy:va2 + 32 length:64 options:MTLResourceStorageModeShared
                deallocator:^(void *, NSUInteger) { std::abort(); }]);
            auto sliceB = [d2 newBufferWithBytesNoCopy:va2 + 64 length:64 options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(sliceB && !s2->imports);

            auto srcA = [d1 newBufferWithLength:64 options:0];
            auto srcB = [d2 newBufferWithLength:64 options:0];
            std::memset(srcA.contents, 0x11, 64);
            std::memset(srcB.contents, 0x22, 64);

            auto q1 = [d1 newCommandQueue];
            auto q2 = [d2 newCommandQueue];
            auto cmd1 = [q1 commandBuffer];
            auto enc1 = [cmd1 blitCommandEncoder];
            [enc1 copyFromBuffer:srcA sourceOffset:0 toBuffer:sliceA destinationOffset:0 size:64];
            [enc1 endEncoding];
            [cmd1 commit];
            [cmd1 waitUntilCompleted];
            CHECK(cmd1.status == MTLCommandBufferStatusCompleted && !cmd1.error);

            auto cmd2 = [q2 commandBuffer];
            auto enc2 = [cmd2 blitCommandEncoder];
            [enc2 copyFromBuffer:srcB sourceOffset:0 toBuffer:sliceB destinationOffset:0 size:64];
            [enc2 endEncoding];
            [cmd2 commit];
            [cmd2 waitUntilCompleted];
            CHECK(cmd2.status == MTLCommandBufferStatusCompleted && !cmd2.error);

            for (size_t i = 0; i < 64; ++i) {
                CHECK(va1[i] == 0x11 && va2[i] == 0x11);
                CHECK(va1[64 + i] == 0x22 && va2[64 + i] == 0x22);
            }
            CHECK(va1[128] == 0x33 && va2[128] == 0x33);
        }
        CHECK(s1->events.frees == s1->events.allocations && s2->events.frees == s2->events.allocations);
    }

    // 4. VA generation change (MAP_FIXED replacing va1) reaps the stale claim so both the new
    //    va1 backing and the surviving va2 backing can be reserved cleanly.
    {
        auto s1 = std::make_shared<Stats>();
        auto s2 = std::make_shared<Stats>();
        @autoreleasepool {
            auto d1 = open(s1, "role");
            auto d2 = open(s2, "role");
            auto stale = [d1 newBufferWithBytesNoCopy:va1 length:page options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(stale);
            void *replaced = mmap(va1, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            CHECK(replaced == va1);
            std::memset(va1, 0x77, page);
            auto freshVa1 = [d2 newBufferWithBytesNoCopy:va1 length:page options:MTLResourceStorageModeShared
                deallocator:nil];
            auto freshVa2 = [d2 newBufferWithBytesNoCopy:va2 length:page options:MTLResourceStorageModeShared
                deallocator:nil];
            CHECK(freshVa1 && freshVa2 && freshVa1.contents == va1 && freshVa2.contents == va2);
            (void)stale;
        }
        CHECK(s1->events.frees == s1->events.allocations && s2->events.frees == s2->events.allocations);
    }

    CHECK(!munmap(va2, page));
    CHECK(!munmap(va1, page));
    std::puts("PASS dual-VA SM_TRUESHARED staged backing overlap guard, disjoint slices and VA generation reap");
}

void overlappingHostPages()
{
    constexpr size_t k4K = 4096;

    // 1. Exact same 4 KiB page wrapped twice simultaneously (QuartzCore 2x2048 B LUTs),
    //    exercising staged ("role", "role-async") and direct-capable ("") modes,
    //    FIFO & LIFO release orders, CPU/GPU coherency, and single-CB aliased blits.
    for (const std::string &mode : {"role", "role-async", ""})
    for (bool fifo : {true, false}) {
        auto mem = std::make_shared<Pages>(1);
        for (size_t i = 0; i < 2048; ++i) {
            mem->base[i] = uint8_t((i * 7 + 3) & 0xffu);
            mem->base[2048 + i] = uint8_t((i * 13 + 0x55) & 0xffu);
        }
        auto counters = std::make_shared<Stats>();
        auto otherCounters = std::make_shared<Stats>();
        auto ret1 = std::make_shared<std::atomic<unsigned>>(0);
        auto ret2 = std::make_shared<std::atomic<unsigned>>(0);
        dispatch_semaphore_t sem1 = dispatch_semaphore_create(0);
        dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
        @autoreleasepool {
            auto d = open(counters, mode);
            auto other = open(otherCounters, mode);
            auto queue = [d newCommandQueue];
            void *expectedBase = mem->base;
            auto b1 = [d newBufferWithBytesNoCopy:mem->base length:k4K options:0
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == expectedBase && n == k4K && ret1->fetch_add(1) == 0);
                    dispatch_semaphore_signal(sem1);
                }];
            auto b2 = [d newBufferWithBytesNoCopy:mem->base length:k4K options:0
                deallocator:^(void *p, NSUInteger n) {
                    CHECK(p == expectedBase && n == k4K && ret2->fetch_add(1) == 0);
                    dispatch_semaphore_signal(sem2);
                }];
            CHECK(b1 && b2 && b1 != b2);
            CHECK(b1.contents == mem->base && b2.contents == mem->base);
            CHECK(b1.length == k4K && b2.length == k4K);
            // Cross-device overlap remains strictly rejected.
            CHECK(![other newBufferWithBytesNoCopy:mem->base length:k4K options:0 deallocator:nil]);

#if defined(XMETAL_FDL)
            @autoreleasepool {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                             width:256 height:1 mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                td.storageMode = MTLStorageModeShared;
                auto t1 = [b1 newLinearTextureWithDescriptor:td offset:0 bytesPerRow:2048 bytesPerImage:2048];
                auto t2 = [b2 newLinearTextureWithDescriptor:td offset:2048 bytesPerRow:2048 bytesPerImage:2048];
                CHECK(t1 && t2 && t1.buffer == b1 && t2.buffer == b2);
                std::array<uint8_t, 2048> got1{}, got2{};
                auto fullRow = MTLRegionMake2D(0, 0, 256, 1);
                [t1 getBytes:got1.data() bytesPerRow:2048 fromRegion:fullRow mipmapLevel:0];
                [t2 getBytes:got2.data() bytesPerRow:2048 fromRegion:fullRow mipmapLevel:0];
                CHECK(!std::memcmp(got1.data(), mem->base, 2048));
                CHECK(!std::memcmp(got2.data(), mem->base + 2048, 2048));
                // CPU write via replaceRegion on t1 is immediately visible through b2.contents.
                uint64_t lutMark = 0x3c003c003c003c00ULL;
                [t1 replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&lutMark bytesPerRow:8];
                CHECK(!std::memcmp(b2.contents, &lutMark, sizeof(lutMark)));
                // Texture upload from host memory covered by both overlapping NoCopy buffers succeeds.
                auto dstTex = [d newTextureWithDescriptor:targetDescriptor(16, 16)];
                CHECK(dstTex);
                [dstTex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:mem->base bytesPerRow:64];
            }
#endif
            // Same-CB aliased write b1 -> read b2 must be byte-exact coherent.
            auto patA = [d newBufferWithLength:2048 options:0];
            auto patB = [d newBufferWithLength:2048 options:0];
            auto readback = [d newBufferWithLength:k4K options:0];
            std::memset(patA.contents, 0x61, 2048);
            std::memset(patB.contents, 0x72, 2048);
            @autoreleasepool {
                auto cmd = [queue commandBuffer];
                auto enc = [cmd blitCommandEncoder];
                [enc copyFromBuffer:patA sourceOffset:0 toBuffer:b1 destinationOffset:0 size:2048];
                [enc copyFromBuffer:patB sourceOffset:0 toBuffer:b2 destinationOffset:2048 size:2048];
                [enc copyFromBuffer:b2 sourceOffset:0 toBuffer:readback destinationOffset:0 size:k4K];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                const auto *rb = static_cast<const uint8_t *>(readback.contents);
                for (size_t i = 0; i < 2048; ++i) {
                    CHECK(rb[i] == 0x61 && mem->base[i] == 0x61);
                    CHECK(rb[2048 + i] == 0x72 && mem->base[2048 + i] == 0x72);
                }
            }
            // Pipelined separate CBs: CB1 writes b1, CB2 immediately reads b2 before waiting CB1.
            std::memset(patA.contents, 0x94, 2048);
            std::memset(readback.contents, 0, k4K);
            @autoreleasepool {
                auto cb1 = [queue commandBuffer];
                auto e1 = [cb1 blitCommandEncoder];
                [e1 copyFromBuffer:patA sourceOffset:0 toBuffer:b1 destinationOffset:0 size:2048];
                [e1 endEncoding];
                auto cb2 = [queue commandBuffer];
                auto e2 = [cb2 blitCommandEncoder];
                [e2 copyFromBuffer:b2 sourceOffset:0 toBuffer:readback destinationOffset:0 size:2048];
                [e2 endEncoding];
                [cb1 commit];
                [cb2 commit];
                [cb1 waitUntilCompleted];
                [cb2 waitUntilCompleted];
                CHECK(cb1.status == MTLCommandBufferStatusCompleted && !cb1.error);
                CHECK(cb2.status == MTLCommandBufferStatusCompleted && !cb2.error);
                const auto *rb = static_cast<const uint8_t *>(readback.contents);
                for (size_t i = 0; i < 2048; ++i) CHECK(rb[i] == 0x94 && mem->base[i] == 0x94);
            }
            // Release in FIFO or LIFO order and verify survivor stays coherent.
            xMetalBuffer *survivor = nil;
            if (fifo) {
                b1 = nil;
                wait(sem1);
                CHECK(ret1->load() == 1 && ret2->load() == 0);
                survivor = b2;
            } else {
                b2 = nil;
                wait(sem2);
                CHECK(ret2->load() == 1 && ret1->load() == 0);
                survivor = b1;
            }
            std::memset(readback.contents, 0, k4K);
            @autoreleasepool {
                auto cmd = [queue commandBuffer];
                auto enc = [cmd blitCommandEncoder];
                [enc copyFromBuffer:survivor sourceOffset:0 toBuffer:readback destinationOffset:0 size:k4K];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                const auto *rb = static_cast<const uint8_t *>(readback.contents);
                for (size_t i = 0; i < 2048; ++i) CHECK(rb[i] == 0x94 && rb[2048 + i] == 0x72);
            }
            survivor = nil;
            b1 = nil;
            b2 = nil;
        }
        if (fifo) wait(sem2); else wait(sem1);
        CHECK(ret1->load() == 1 && ret2->load() == 1);
        CHECK(counters->freed == counters->imports &&
              counters->events.frees == counters->events.allocations);
    }

    // 2. Partially overlapping ranges: [base, 8192] & [base+4096, 4096], plus
    //    multi-OS-page [base, 2*page] & [base+page, 2*page], plus mixed direct+staged overlap.
    for (const std::string &mode : {"role", "role-async", ""})
    for (bool fifo : {true, false}) {
        auto mem = std::make_shared<Pages>(3);
        std::memset(mem->base, 0x22, mem->bytes);
        auto counters = std::make_shared<Stats>();
        @autoreleasepool {
            auto d = open(counters, mode);
            auto queue = [d newCommandQueue];
            // 2a. [base, 8192] and [base+4096, 4096]
            {
                auto wide = [d newBufferWithBytesNoCopy:mem->base length:8192 options:0 deallocator:nil];
                auto tail = [d newBufferWithBytesNoCopy:mem->base + k4K length:k4K options:0 deallocator:nil];
                CHECK(wide && tail && wide.contents == mem->base && tail.contents == mem->base + k4K);
                CHECK(wide.length == 8192 && tail.length == k4K);
                auto src1 = [d newBufferWithLength:k4K options:0];
                auto src2 = [d newBufferWithLength:k4K options:0];
                auto dst = [d newBufferWithLength:8192 options:0];
                std::memset(src1.contents, 0x31, k4K);
                std::memset(src2.contents, 0x42, k4K);
                auto cmd = [queue commandBuffer];
                auto enc = [cmd blitCommandEncoder];
                [enc copyFromBuffer:src1 sourceOffset:0 toBuffer:wide destinationOffset:0 size:k4K];
                [enc copyFromBuffer:src2 sourceOffset:0 toBuffer:tail destinationOffset:0 size:k4K];
                [enc copyFromBuffer:wide sourceOffset:0 toBuffer:dst destinationOffset:0 size:8192];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                const auto *got = static_cast<const uint8_t *>(dst.contents);
                for (size_t i = 0; i < k4K; ++i) {
                    CHECK(got[i] == 0x31 && mem->base[i] == 0x31);
                    CHECK(got[k4K + i] == 0x42 && mem->base[k4K + i] == 0x42);
                }
                if (fifo) { wide = nil; tail = nil; } else { tail = nil; wide = nil; }
            }
            // 2b. [base, 2*page] and [base+page, 2*page] (direct import in "" mode, staged in "role*")
            {
                auto first = [d newBufferWithBytesNoCopy:mem->base length:2 * page options:0 deallocator:nil];
                auto second = [d newBufferWithBytesNoCopy:mem->base + page length:2 * page options:0 deallocator:nil];
                CHECK(first && second && first.contents == mem->base && second.contents == mem->base + page);
                auto src = [d newBufferWithLength:page options:0];
                auto out = [d newBufferWithLength:page options:0];
                std::memset(src.contents, 0x85, page);
                auto cb1 = [queue commandBuffer];
                auto e1 = [cb1 blitCommandEncoder];
                [e1 copyFromBuffer:src sourceOffset:0 toBuffer:first destinationOffset:page size:page];
                [e1 endEncoding];
                auto cb2 = [queue commandBuffer];
                auto e2 = [cb2 blitCommandEncoder];
                [e2 copyFromBuffer:second sourceOffset:0 toBuffer:out destinationOffset:0 size:page];
                [e2 endEncoding];
                [cb1 commit];
                [cb2 commit];
                [cb1 waitUntilCompleted];
                [cb2 waitUntilCompleted];
                CHECK(cb1.status == MTLCommandBufferStatusCompleted && !cb1.error);
                CHECK(cb2.status == MTLCommandBufferStatusCompleted && !cb2.error);
                for (size_t i = 0; i < page; ++i)
                    CHECK(static_cast<const uint8_t *>(out.contents)[i] == 0x85 && mem->base[page + i] == 0x85);
                if (fifo) { first = nil; second = nil; } else { second = nil; first = nil; }
            }
            // 2c. Mixed direct [base, page] + staged [base, 4096] in "" mode
            if (mode.empty()) {
                auto direct = [d newBufferWithBytesNoCopy:mem->base length:page options:0 deallocator:nil];
                auto staged = [d newBufferWithBytesNoCopy:mem->base length:k4K options:0 deallocator:nil];
                CHECK(direct && staged);
                auto src = [d newBufferWithLength:k4K options:0];
                auto out = [d newBufferWithLength:k4K options:0];
                std::memset(src.contents, 0xb7, k4K);
                auto cb1 = [queue commandBuffer];
                auto e1 = [cb1 blitCommandEncoder];
                [e1 copyFromBuffer:src sourceOffset:0 toBuffer:direct destinationOffset:0 size:k4K];
                [e1 endEncoding];
                auto cb2 = [queue commandBuffer];
                auto e2 = [cb2 blitCommandEncoder];
                [e2 copyFromBuffer:staged sourceOffset:0 toBuffer:out destinationOffset:0 size:k4K];
                [e2 endEncoding];
                [cb1 commit];
                [cb2 commit];
                [cb1 waitUntilCompleted];
                [cb2 waitUntilCompleted];
                CHECK(cb1.status == MTLCommandBufferStatusCompleted && !cb1.error);
                CHECK(cb2.status == MTLCommandBufferStatusCompleted && !cb2.error);
                for (size_t i = 0; i < k4K; ++i)
                    CHECK(static_cast<const uint8_t *>(out.contents)[i] == 0xb7);
                if (fifo) { direct = nil; staged = nil; } else { staged = nil; direct = nil; }
            }
        }
        CHECK(counters->freed == counters->imports &&
              counters->events.frees == counters->events.allocations);
    }

    // 3. IOSurface strict non-aliasing remains untouched (both direct and staged).
    for (const std::string &mode : {"", "role"}) {
        auto counters = std::make_shared<Stats>();
        IOSurfaceRef surface = makeImage(64, 64, 256, 16384);
        CHECK(surface);
        @autoreleasepool {
            auto d = open(counters, mode);
            auto desc = targetDescriptor(64, 64);
            desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            auto tex = [d newTextureWithDescriptor:desc iosurface:surface plane:0];
            CHECK(tex && tex.iosurface == surface);
            CHECK(![d newBufferWithBytesNoCopy:IOSurfaceGetBaseAddress(surface)
                                        length:k4K options:0 deallocator:nil]);
        }
        CHECK(!IOSurfaceGetUseCount(surface));
        CFRelease(surface);
    }
    std::puts("PASS overlapping same-page & partial hostBytes NoCopy (2x2048B LUTs, FIFO/LIFO, direct+staged, IOSurface guard)");
}

void vmProbeFailureGuards()
{
    auto counters = std::make_shared<Stats>();
    auto d = open(counters);
    const size_t pg = size_t(getpagesize());
    // Unmapped address (KERN_INVALID_ADDRESS) and PROT_NONE page must still be rejected cleanly.
    void *gone = mmap(nullptr, pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(gone != MAP_FAILED);
    CHECK(!munmap(gone, pg));
    CHECK(![d newBufferWithBytesNoCopy:gone length:pg options:MTLResourceStorageModeShared deallocator:nil]);
    void *noAccess = mmap(nullptr, pg, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(noAccess != MAP_FAILED);
    CHECK(![d newBufferWithBytesNoCopy:noAccess length:pg options:MTLResourceStorageModeShared deallocator:nil]);
    CHECK(!munmap(noAccess, pg));
    // Writable page-aligned memory still imports directly.
    void *ok = mmap(nullptr, pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(ok != MAP_FAILED);
    @autoreleasepool {
        auto b = [d newBufferWithBytesNoCopy:ok length:pg options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(b && b.contents == ok && counters->imports == 1);
    }
    CHECK(!munmap(ok, pg) && counters->freed == 1);
    std::puts("PASS NoCopy VM guard distinguishes unmapped/PROT_NONE from valid page-aligned hostBytes");
}
#endif
} // namespace

int main(int argc, const char **argv)
{
#if !defined(XMETAL_APPLE_REFERENCE)
#if defined(XMETAL_FDL)
    if (argc == 2 && !std::strcmp(argv[1], "astc-only")) {
        @autoreleasepool { ownedASTC(); astc(); textureLayout(); }
        return 0;
    }
#endif
    if (argc == 2) {
        @autoreleasepool { failure(argv[1]); }
        std::printf("PASS no-copy failure mode %s\n", argv[1]);
        return 0;
    }
    @autoreleasepool {
        graphConstantImport();
        graphFileConstantImport();
        graphOwnedConstantImport();
        rejection();
#if defined(XMETAL_FDL)
        shareTexture();
        linear();
        ownedASTC();
        astc();
        textureLayout();
        writableNoCopy();
        stagedTextureTail();
        readonlySampling();
#endif
        pin();
        race();
        stagedFallback();
        staleHostVaDetach();
        vmBoundaryAndCowProtection();
        staleDetachConcurrentRace();
        stagedIOSurfaceWritebackBeforeScheduled();
        subpageHeapAndUncachedNoCopy();
        textureUploadFromNoCopy();
        noCopySnapshots();
        noCopyHostAccess();
        dualVaStagedBackingOverlap();
        overlappingHostPages();
        vmProbeFailureGuards();
    }
#else
    (void)argc;
    (void)argv;
#endif
    transfer(false);
    transfer(true);
#if defined(XMETAL_APPLE_REFERENCE)
    std::puts("PASS macOS Metal no-copy shared page visibility and both reference modes");
#else
    std::puts("PASS host no-copy import, overlap, release, reentry, command lifetime and shared page visibility");
#endif
}
