// SPDX-License-Identifier: BSD-2-Clause-Patent
// Build a separate XMETAL_APPLE_REFERENCE binary to exercise the public
// shared heap API and verify actual Apple GPU copy and texture contents.
#import <Metal/Metal.h>
#include "../NativeAdrenoFlexABI.hpp"
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>
#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
using Device = id<MTLDevice>;
using BufferObject = id<MTLBuffer>;
#else
#import "../xMetalIOSurface.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include <mach/mach_vm.h>
#include <sys/resource.h>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <thread>
#include <set>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using BufferObject = xMetalBuffer *;
@interface xMetalHeap (HeapTests)
- (MTLResourceOptions)unfilteredResourceOptions;
@end
@interface xMetalDevice (HeapTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

namespace {
const size_t page = size_t(getpagesize());
constexpr auto options = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked;

MTLHeapDescriptor *descriptor(size_t bytes)
{
    auto d = [MTLHeapDescriptor new];
    d.storageMode = MTLStorageModeShared;
    d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    d.type = MTLHeapTypeAutomatic;
    d.size = bytes;
    return d;
}

MTLTextureDescriptor *texture()
{
    auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                              width:37 height:11 mipmapped:NO];
    t.storageMode = MTLStorageModeShared;
    t.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return t;
}

void transfer(Device d, BufferObject src, BufferObject dst, size_t bytes)
{
    auto q = [d newCommandQueue];
    auto cmd = [q commandBuffer];
    auto enc = [cmd blitCommandEncoder];
    [enc copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:bytes];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
}

void reference(Device d)
{
    auto plan = [d heapBufferSizeAndAlignWithLength:page+12 options:0];
    auto imagePlan = [d heapTextureSizeAndAlignWithDescriptor:texture()];
    CHECK(plan.align && plan.size >= page+12 && imagePlan.align && imagePlan.size >= 37*11*4);
    auto heap = [d newHeapWithDescriptor:descriptor(page*16)];
    CHECK(heap && heap.device == d && heap.size >= page*16 && !heap.usedSize);
    CHECK(heap.currentAllocatedSize == heap.size && heap.type == MTLHeapTypeAutomatic);
    CHECK(heap.resourceOptions == options && heap.hazardTrackingMode == MTLHazardTrackingModeTracked);
    auto a = [heap newBufferWithLength:page+12 options:0];
    auto b = [heap newBufferWithLength:page+12 options:options];
    CHECK(a && b && a.heap == heap && b.heap == heap && a.contents != b.contents);
    CHECK(!a.heapOffset && !b.heapOffset);
    CHECK(a.length == page+12 && a.hazardTrackingMode == MTLHazardTrackingModeTracked);
    CHECK(heap.usedSize >= a.length + b.length && heap.usedSize <= heap.size);
    CHECK([heap maxAvailableSizeWithAlignment:0] <= heap.size - heap.usedSize);
    std::memset(a.contents,0xa3,a.length);
    std::memset(b.contents,0x41,b.length);
    transfer(d,a,b,a.length);
    CHECK(!std::memcmp(a.contents,b.contents,a.length));
    std::memset(b.contents,0x19,b.length);
    transfer(d,b,a,b.length);
    CHECK(!std::memcmp(a.contents,b.contents,a.length));
    auto t = [heap newTextureWithDescriptor:texture()];
    CHECK(t && t.heap == heap && !t.heapOffset && t.width == 37 && t.height == 11 && !t.buffer);
    std::array<uint32_t,37*11> input{}, output{};
    for (unsigned i = 0; i < input.size(); ++i) input[i] = 0xff102030u + i;
    const auto area = MTLRegionMake2D(0,0,37,11);
    [t replaceRegion:area mipmapLevel:0 withBytes:input.data() bytesPerRow:37*4];
    [t getBytes:output.data() bytesPerRow:37*4 fromRegion:area mipmapLevel:0];
    CHECK(input == output);
    std::puts("PASS tracked automatic heap, two copy queues, 407 BGRA pixels");
}

void placedReference(Device d)
{
    auto desc = descriptor(12*page);
    desc.type = MTLHeapTypePlacement;
    auto heap = [d newHeapWithDescriptor:desc];
    CHECK(heap && heap.type == MTLHeapTypePlacement);
    auto a = [heap newBufferWithLength:page options:options offset:3*page];
    auto b = [heap newBufferWithLength:page options:options offset:page];
    CHECK(a && b && a.heapOffset == 3*page && b.heapOffset == page);
    std::memset(a.contents,0x76,page);
    std::memset(b.contents,0x90,page);
    transfer(d,a,b,page);
    CHECK(!std::memcmp(a.contents,b.contents,page));
    auto t = [heap newTextureWithDescriptor:texture() offset:8*page];
    CHECK(t && t.heap == heap && t.heapOffset == 8*page);
    auto view = [t newTextureViewWithPixelFormat:t.pixelFormat];
    CHECK(view && view.heapOffset == t.heapOffset);
    std::array<uint32_t,37*11> input{}, output{};
    input.fill(0xff524319);
    auto area = MTLRegionMake2D(0,0,37,11);
    [t replaceRegion:area mipmapLevel:0 withBytes:input.data() bytesPerRow:37*4];
    [view getBytes:output.data() bytesPerRow:37*4 fromRegion:area mipmapLevel:0];
    CHECK(input == output);
    std::puts("PASS tracked placement heap, explicit buffer copy and 407 BGRA view pixels");
}

#ifndef XMETAL_APPLE_REFERENCE
struct Wire final : Channel {
    struct Import { uint64_t address, bytes, gpu; };
    struct Job { uint64_t fence; NativeAdrenoAbiSubmitBuffer ib; };
    std::map<uint64_t,Import> imports;
    std::deque<Job> pending;
    Events events;
    HostChannel host{events};
    std::mutex lock;
    std::condition_variable progress;
    unsigned credits = 0, attempts = 0, released = 0, graphicsIBs = 0;
    bool holdSubmit = false, inSubmit = false, queriesDone = false;
    bool allowGraphics = false, failPrivateFree = false;
    enum Fault { None, Deny, Map, Lost, Free, Timeout } fault = None;

    Wire() { host.params.flags |= NativeAdrenoParamsImportRwCoherent; host.allowPrivateBuffers = true; }
    bool concurrentWait() const override { return true; }
    IOReturn map(uint32_t token, void **ptr, uint64_t *n) override
    {
        std::lock_guard<std::mutex> guard(lock);
        return host.map(token,ptr,n);
    }
    IOReturn unmap(uint32_t token, void *ptr) override
    {
        std::lock_guard<std::mutex> guard(lock);
        return host.unmap(token,ptr);
    }
    IOReturn close() override
    {
        std::lock_guard<std::mutex> guard(lock);
        return host.close();
    }
    void grant(unsigned n)
    {
        std::lock_guard<std::mutex> guard(lock);
        credits += n;
        progress.notify_all();
    }
    unsigned submissions()
    {
        std::lock_guard<std::mutex> guard(lock);
        return events.submissions;
    }
    void awaitWait()
    {
        std::unique_lock<std::mutex> guard(lock);
        CHECK(progress.wait_for(guard,std::chrono::seconds(5),[&] { return events.waits; }));
    }
    void *translate(uint64_t va, size_t length)
    {
        for (const auto &[key,block] : imports) {
            if (va < block.gpu || va - block.gpu >= block.bytes) continue;
            CHECK(block.gpu && length <= block.bytes - (va - block.gpu));
            return reinterpret_cast<void *>(block.address + (va - block.gpu));
        }
        return host.translate(va,length,3);
    }
    void execute(const NativeAdrenoAbiSubmitBuffer &ib)
    {
        CHECK(ib.bytes && ib.iova == host.bo(ib.handle).va);
        auto p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        if (allowGraphics && ((ib.bytes % 28) || p[0] != 0x70758005)) {
            ++graphicsIBs;
            return;
        }
        CHECK(!(ib.bytes % 28));
        for (size_t i = 0; i < ib.bytes / 28; ++i, p += 7) {
            CHECK(p[0] == 0x70758005 && p[1] && p[1] <= 1024 && p[6] == 0x70928000);
            const uint64_t from = p[2] | (uint64_t(p[3]) << 32);
            const uint64_t to = p[4] | (uint64_t(p[5]) << 32);
            const auto length = size_t(p[1]) * 4;
            std::memcpy(translate(to,length),translate(from,length),length);
        }
    }
    IOReturn call(uint32_t kind, const void *in, size_t n, void *out, size_t bytes) override
    {
        std::unique_lock<std::mutex> guard(lock);
        auto read = [&](auto &v) { CHECK(in && n == sizeof(v)); std::memcpy(&v,in,n); };
        auto reply = [&](auto v) { CHECK(out && bytes == sizeof(v)); std::memcpy(out,&v,bytes); };
        if (kind == NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport q{}; read(q);
            CHECK(q.address && !(q.address % page) && q.bytes && !(q.bytes % page));
            const auto key = UINT64_C(0x100000000) + ++attempts;
            if (fault == Deny) return kIOReturnNotPermitted;
            for (const auto &[id,other] : imports)
                CHECK(other.address+other.bytes <= q.address || q.address+q.bytes <= other.address);
            imports.emplace(key, Import{q.address,q.bytes,0});
            if (fault == Lost) return kIOReturnIOError;
            reply(NativeAdrenoAbiBoAllocReply{key});
            return kIOReturnSuccess;
        }
        if (kind == NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap q{}; read(q);
            if (imports.count(q.handle)) {
                CHECK(q.permissions == 3 && q.writeback == 1 && q.shareability == 3 &&
                      q.reserved == xmetal::driver::abi::MapRequireWritableCoherentImport);
                if (fault == Map) return kIOReturnUnsupported;
                CHECK(!imports.at(q.handle).gpu && q.iova);
                imports.at(q.handle).gpu = q.iova;
                reply(NativeAdrenoAbiBoMapReply{q.iova});
                return kIOReturnSuccess;
            }
        }
        if (kind == NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree q{}; read(q);
            if (imports.count(q.handle)) {
                if (fault == Free) return kIOReturnIOError;
                imports.erase(q.handle);
                ++released;
                return kIOReturnSuccess;
            }
            if (failPrivateFree) return kIOReturnIOError;
        }
        if (kind == NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence q{}; read(q);
            CHECK(!pending.empty() && q.fence == pending.front().fence);
            ++events.waits;
            progress.notify_all();
            CHECK(progress.wait_for(guard,std::chrono::seconds(5),[&] { return credits; }));
            --credits;
            if (fault == Timeout) return kIOReturnTimeout;
            execute(pending.front().ib);
            pending.pop_front();
            return kIOReturnSuccess;
        }
        if (kind == NativeAdrenoMethodSubmit && holdSubmit) {
            inSubmit = true;
            progress.notify_all();
            CHECK(progress.wait_for(guard,std::chrono::seconds(10),[&] { return !holdSubmit; }));
        }
        auto status = host.call(kind,in,n,out,bytes);
        if (!status && kind == NativeAdrenoMethodSubmit) {
            CHECK(host.busy && pending.size() < Session::flightLimit);
            host.busy = false;
            pending.push_back({static_cast<NativeAdrenoAbiSubmitReply *>(out)->fence,host.ib});
        }
        return status;
    }
};

struct Fixture {
    Wire *wire;
    std::shared_ptr<Session> session;
    Device device;
    explicit Fixture(bool capable = true, uint64_t vaSize = 0)
    {
        auto channel = std::make_unique<Wire>();
        wire = channel.get();
        if (vaSize) wire->host.device.va_size = vaSize;
        if (!capable) wire->host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        CHECK(!Session::open(std::move(channel),session));
        device = [[xMetalDevice alloc] initWithSession:session];
    }
    void submit(Buffer *src, Buffer *dst, Session::Ticket &ticket)
    {
        Session::Batch batch(*session);
        const Copy copy{src,0,dst,0,64};
        CHECK(!batch.blit(&copy,1));
        CHECK(!batch.submit(1000000000,ticket));
    }
    void retire(Session::Ticket ticket)
    {
        Completion done;
        CHECK(!session->retire(ticket,done) && done.retired);
    }
};

void ranges()
{
    Fixture unavailable(false);
    CHECK(![unavailable.device newHeapWithDescriptor:descriptor(page)]);
    CHECK(![unavailable.device heapBufferSizeAndAlignWithLength:64 options:0].size);
    {
        auto pdesc = descriptor(page*2);
        pdesc.storageMode = MTLStorageModePrivate;
        auto pplan = [unavailable.device heapBufferSizeAndAlignWithLength:64 options:MTLResourceStorageModePrivate];
        CHECK(pplan.size == page && pplan.align == page);
        auto pheap = [unavailable.device newHeapWithDescriptor:pdesc];
        CHECK(pheap && pheap.storageMode == MTLStorageModePrivate && pheap.resourceOptions == 0x220);
        auto pbuf = [pheap newBufferWithLength:64 options:MTLResourceStorageModePrivate];
        CHECK(pbuf && !pbuf.contents && pbuf.storageMode == MTLStorageModePrivate);
    }
    Fixture f;
    Device d = f.device;
    CHECK(![d newHeapWithDescriptor:descriptor(0)] && ![d newHeapWithDescriptor:descriptor(NSUIntegerMax)]);
    for (unsigned i = 0; i < 4; ++i) {
        auto bad = descriptor(page);
        if (i == 0) bad.storageMode = MTLStorageModeMemoryless;
        if (i == 1) bad.type = MTLHeapTypeSparse;
        if (i == 2) bad.hazardTrackingMode = (MTLHazardTrackingMode)99;
        if (i == 3) bad.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        CHECK(![d newHeapWithDescriptor:bad]);
    }
    CHECK(![d heapBufferSizeAndAlignWithLength:64 options:MTLResourceStorageModeMemoryless].size);
    CHECK(![d heapBufferSizeAndAlignWithLength:NSUIntegerMax options:0].size);
    auto plan = [d heapBufferSizeAndAlignWithLength:page+1 options:0];
    CHECK(plan.size == page*2 && plan.align == page);
    CHECK(!f.wire->attempts && !d.currentAllocatedSize);
    @autoreleasepool {
        auto h = [d newHeapWithDescriptor:descriptor(page*5-1)];
        CHECK(h && h.size == page*5 && h.allocatedSize == h.size && d.currentAllocatedSize == h.size);
        CHECK(![h newBufferWithLength:1 options:0 offset:0] && ![h newTextureWithDescriptor:texture() offset:0]);
        CHECK(![h newBufferWithLength:0 options:0] && ![h newBufferWithLength:1 options:MTLResourceHazardTrackingModeUntracked]);
        CHECK(![h maxAvailableSizeWithAlignment:3]);
        for (auto fault : {Wire::Deny, Wire::Map}) {
            f.wire->fault = fault;
            CHECK(![h newBufferWithLength:64 options:0]);
            CHECK(h.usedSize == 0 && d.currentAllocatedSize == h.size);
        }
        f.wire->fault = Wire::None;
        auto a = [h newBufferWithLength:37 options:0];
        CHECK(a && !a.heapOffset && a.length == 37 && a.allocatedSize == page && h.usedSize == page);
        CHECK(![d newBufferWithBytesNoCopy:a.contents length:page options:0 deallocator:nil]);
        CHECK(![d newBufferWithBytesNoCopy:static_cast<uint8_t *>(a.contents)+page length:page options:0 deallocator:nil]);
        CHECK([h maxAvailableSizeWithAlignment:2*page] == 3*page);
        xMetalBuffer *tail = nil;
        @autoreleasepool {
            auto b = [h newBufferWithLength:page+1 options:0];
            tail = [h newBufferWithLength:page options:options];
            CHECK(!b.heapOffset && b.allocatedSize == plan.size && !tail.heapOffset);
            CHECK(uintptr_t(tail.contents) == uintptr_t(a.contents)+3*page);
            CHECK(uintptr_t(b.contents) == uintptr_t(a.contents)+page && a.gpuAddress != b.gpuAddress);
            CHECK([h maxAvailableSizeWithAlignment:0] == page && h.usedSize == 4*page);
            CHECK(d.currentAllocatedSize == h.size && ![h newBufferWithLength:page+1 options:0]);
        }
        CHECK(tail.contents && h.usedSize == 2*page && [h maxAvailableSizeWithAlignment:0] == 2*page);
        CHECK(![h newBufferWithLength:page*3 options:0]);
        auto next = [h newBufferWithLength:2*page options:0];
        CHECK(next && !next.heapOffset && next.heap == h);
        CHECK(uintptr_t(next.contents) == uintptr_t(a.contents)+page);
        auto t = [h newTextureWithDescriptor:texture()];
        CHECK(t && !t.heapOffset && h.usedSize == h.size);
        auto view = [t newTextureViewWithPixelFormat:t.pixelFormat];
        CHECK(view && view.heap == h && view.heapOffset == t.heapOffset);
        CHECK(![h newTextureWithDescriptor:texture()]);
        auto bad = texture();
        bad.mipmapLevelCount = 2;
        CHECK(![d heapTextureSizeAndAlignWithDescriptor:bad].size && ![h newTextureWithDescriptor:bad]);
        CHECK(a.contents && next.contents && tail.contents && view.heap && d.currentAllocatedSize == h.size);
    }
    CHECK(!d.currentAllocatedSize && f.wire->imports.empty());
    std::puts("PASS heap ranges, page isolation, fragmentation, FDL plan and import rollback");
}

void heapCapacity()
{
    Fixture f;
    auto d = f.device;
    const auto limit = d.maxBufferLength;
    const auto window = f.session->info().va_size;
    CHECK(limit && !(limit % page) && window == 2*limit);
    CHECK(![d newHeapWithDescriptor:descriptor(window+1)]);
    CHECK(![d heapBufferSizeAndAlignWithLength:limit+1 options:0].size);
    @autoreleasepool {
        // Each resource has its own import. The heap only reserves the arena.
        auto h = [d newHeapWithDescriptor:descriptor(window-1)];
        CHECK(h && h.size == window && d.currentAllocatedSize == window);
        CHECK(![d newHeapWithDescriptor:descriptor(page)]);
        CHECK([h maxAvailableSizeWithAlignment:page] == limit);
        CHECK(![h newBufferWithLength:limit+1 options:0] && !h.usedSize && !f.wire->attempts);
        auto a = [h newBufferWithLength:limit options:0];
        CHECK(a && [h maxAvailableSizeWithAlignment:0] == limit);
        auto b = [h newBufferWithLength:limit-1 options:0];
        CHECK(b && b.contents != a.contents && h.usedSize == window && ![h maxAvailableSizeWithAlignment:0]);
        CHECK(d.currentAllocatedSize == window && f.wire->imports.size() == 2);
        CHECK(a.allocatedSize == limit && b.allocatedSize == limit);
    }
    CHECK(!d.currentAllocatedSize && f.wire->released == 2);
    std::puts("PASS heap capacity across multiple imports, per-resource limit and reservation accounting");
}

// ASan and TSan intercept mlock as a no-op. VM mapping checks apply to every build.
constexpr bool nativeWiring = !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer);

bool heapRegion(mach_vm_address_t base, size_t length)
{
    mach_vm_address_t address = base;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    auto status = mach_vm_region(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64,
                                 reinterpret_cast<vm_region_info_t>(&info), &count, &object);
    if (object) mach_port_deallocate(mach_task_self(), object);
    CHECK(status == KERN_SUCCESS || status == KERN_INVALID_ADDRESS);
    if (status == KERN_INVALID_ADDRESS || address > base) return false;
    CHECK(address + size >= base + length && (info.protection & VM_PROT_DEFAULT) == VM_PROT_DEFAULT);
    if (nativeWiring) CHECK(info.user_wired_count);
    return true;
}

void wiredPlacement()
{
    constexpr size_t bytes = 10 * 1024 * 1024;
    Fixture f(true, 32 * 1024 * 1024);
    auto d = f.device;
    auto desc = descriptor(bytes);
    desc.type = MTLHeapTypePlacement;
    for (auto invalid : {0x200200UL, 0x400200UL, 0x700200UL, 0x600201UL, 0x600300UL, 0x600220UL}) {
        desc.resourceOptions = invalid;
        CHECK(![d newHeapWithDescriptor:desc] && !d.currentAllocatedSize);
    }
    desc.resourceOptions = 0x600200;
    CHECK(desc.storageMode == MTLStorageModeShared && desc.hazardTrackingMode == MTLHazardTrackingModeTracked);
    if (nativeWiring) {
        rlimit saved{};
        CHECK(!getrlimit(RLIMIT_MEMLOCK, &saved));
        rlimit limited{page, saved.rlim_max};
        CHECK(!setrlimit(RLIMIT_MEMLOCK, &limited));
        CHECK(![d newHeapWithDescriptor:desc] && !d.currentAllocatedSize && !f.wire->attempts);
        CHECK(!setrlimit(RLIMIT_MEMLOCK, &saved));
    }
    Session::Ticket ticket;
    mach_vm_address_t base = 0;
    auto dst = [d newBufferWithLength:64 options:0];
    CHECK(dst);
    @autoreleasepool {
        auto h = [d newHeapWithDescriptor:desc];
        CHECK(h && h.type == MTLHeapTypePlacement && h.size == bytes && !h.usedSize);
        CHECK(h.resourceOptions == options && h.unfilteredResourceOptions == 0x600200);
        CHECK(d.currentAllocatedSize == bytes + dst.allocatedSize);
        auto a = [h newBufferWithLength:page options:options offset:bytes-page];
        auto alias = [h newBufferWithLength:page options:0 offset:bytes-page];
        CHECK(a && alias && a != alias && a.contents && a.contents == alias.contents);
        CHECK(a.backing == alias.backing && a.gpuAddress == alias.gpuAddress && alias.resourceOptions == options);
        CHECK(a.heapOffset == bytes-page && h.usedSize == page && f.wire->attempts == 1);
        base = uintptr_t(a.contents) - a.heapOffset;
        CHECK(heapRegion(base, bytes));
        CHECK(![h newBufferWithLength:page options:MTLResourceHazardTrackingModeUntracked offset:bytes-page]);
        CHECK(![h newBufferWithLength:page options:desc.resourceOptions offset:bytes-page]);
        std::memset(a.contents, 0x52, page);
        a = nil;
        CHECK(static_cast<uint8_t *>(alias.contents)[page-1] == 0x52);
        std::memset(alias.contents, 0x93, 64);
        auto t = [h newTextureWithDescriptor:texture() offset:0];
        auto u = [h newTextureWithDescriptor:texture() offset:0];
        CHECK(t && u && t != u && t.backing == u.backing && f.wire->attempts == 2);
        std::array<uint32_t,37*11> input{}, output{};
        for (size_t i = 0; i < input.size(); ++i) input[i] = 0xff102030u + i;
        auto area = MTLRegionMake2D(0,0,37,11);
        [t replaceRegion:area mipmapLevel:0 withBytes:input.data() bytesPerRow:37*4];
        t = nil;
        [u getBytes:output.data() bytesPerRow:37*4 fromRegion:area mipmapLevel:0];
        CHECK(input == output);
        f.submit(alias.backing,dst.backing,ticket);
    }
    CHECK(heapRegion(base, bytes) && f.wire->imports.size() == 1 && f.wire->released == 1);
    f.wire->grant(1);
    f.retire(ticket);
    for (size_t i = 0; i < 64; ++i) CHECK(static_cast<uint8_t *>(dst.contents)[i] == 0x93);
    CHECK(!heapRegion(base, page) && f.wire->imports.empty() && f.wire->released == 2);
    CHECK(d.currentAllocatedSize == dst.allocatedSize);
    if (nativeWiring) std::puts("PASS 10 MiB VM wire, lock limit rollback and release after retirement");
    std::puts("PASS 0x600200 placement, buffer/texture aliases, readback and final fence release");
}

void placementReuse()
{
    Fixture f;
    auto desc = descriptor(2*page);
    desc.type = MTLHeapTypePlacement;
    auto h = [f.device newHeapWithDescriptor:desc];
    auto a = [h newBufferWithLength:64 options:0 offset:0];
    auto alias = [h newBufferWithLength:64 options:options offset:0];
    auto b = [h newBufferWithLength:64 options:0 offset:page];
    CHECK(a && alias && a.backing == alias.backing && b && h.usedSize == h.size);
    a = nil;
    CHECK(alias.contents && b.contents && !f.wire->released);
    // No autorelease pool drain between dropping the last owners and reusing the pages.
    alias = nil;
    b = nil;
    CHECK(!h.usedSize && f.wire->released == 2 && f.wire->imports.empty());
    CHECK([h maxAvailableSizeWithAlignment:page] == h.size && f.device.currentAllocatedSize == h.size);
    auto whole = [h newBufferWithLength:h.size options:0 offset:0];
    CHECK(whole && whole.allocatedSize == h.size && f.wire->attempts == 3);
    std::puts("PASS immediate placement reuse after releasing aliases and adjacent buffers");
}

void placement()
{
    Fixture f;
    auto desc = descriptor(6*page);
    desc.type = MTLHeapTypePlacement;
    auto h = [f.device newHeapWithDescriptor:desc];
    CHECK(h && ![h newBufferWithLength:1 options:0] && ![h newTextureWithDescriptor:texture()]);
    CHECK(![h newBufferWithLength:1 options:0 offset:1] && ![h newBufferWithLength:1 options:0 offset:h.size]);
    CHECK(![h newBufferWithLength:page+1 options:0 offset:5*page]);
    CHECK(![h newTextureWithDescriptor:texture() offset:NSUIntegerMax-page+1]);
    CHECK(![h newTextureWithDescriptor:texture() offset:page-1] && !f.wire->attempts);
    CHECK([h setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateNonVolatile);
    Session::Ticket ticket;
    auto dst = [f.device newBufferWithLength:64 options:0];
    @autoreleasepool {
        auto b = [h newBufferWithLength:2*page options:0 offset:2*page];
        CHECK(b && b.heapOffset == 2*page && h.usedSize == 2*page);
        CHECK(![h newBufferWithLength:2*page options:0 offset:page]);
        CHECK(![h newBufferWithLength:page options:0 offset:3*page]);
        CHECK(![h newBufferWithLength:page options:0 offset:2*page]);
        CHECK(![h newBufferWithLength:2*page options:MTLResourceStorageModePrivate offset:2*page]);
        auto alias = [h newBufferWithLength:2*page options:options offset:2*page];
        CHECK(alias && alias != b && alias.contents == b.contents && alias.backing == b.backing);
        CHECK(f.wire->attempts == 1 && f.wire->imports.size() == 1 && h.usedSize == 2*page);
        CHECK([h maxAvailableSizeWithAlignment:page] == 2*page);
        std::memset(b.contents,0x34,64);
        b = nil;
        auto other = [h newBufferWithLength:2*page options:0 offset:2*page];
        CHECK(other && other.backing == alias.backing);
        auto t = [h newTextureWithDescriptor:texture() offset:4*page];
        auto u = [h newTextureWithDescriptor:texture() offset:4*page];
        CHECK(t && u && t != u && t.backing == u.backing && t.heapOffset == 4*page && h.usedSize == 3*page);
        CHECK(f.wire->attempts == 2 && f.device.currentAllocatedSize == h.size + dst.allocatedSize);
        f.submit(alias.backing,dst.backing,ticket);
        CHECK([h setPurgeableState:MTLPurgeableStateVolatile] == MTLPurgeableStateNonVolatile);
        CHECK([h setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateVolatile);
    }
    CHECK(h.usedSize == 2*page && ![h newBufferWithLength:2*page options:0 offset:2*page]);
    CHECK([h setPurgeableState:MTLPurgeableStateEmpty] == MTLPurgeableStateVolatile);
    f.wire->grant(1);
    f.retire(ticket);
    CHECK(!h.usedSize && f.wire->released == 2 && f.wire->imports.empty());
    CHECK(static_cast<uint8_t *>(dst.contents)[0] == 0x34);
    CHECK([h setPurgeableState:MTLPurgeableStateNonVolatile] == MTLPurgeableStateEmpty);
    CHECK([h setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateNonVolatile);
    auto recycled = [h newBufferWithLength:2*page options:0 offset:2*page];
    CHECK(recycled && recycled.heapOffset == 2*page && f.wire->attempts == 3);
    std::puts("PASS placement aliases, partial overlap rejection, flight retention and idle purge");
}

void pressure(bool placement)
{
    Fixture f;
    auto desc = descriptor(page*8);
    if (placement) desc.type = MTLHeapTypePlacement;
    auto h = [f.device newHeapWithDescriptor:desc];
    CHECK(h);
    std::array<BufferObject,24> live{};
    auto contend = [&](bool acquire) {
        std::array<std::thread,24> workers;
        for (size_t i = 0; i < workers.size(); ++i)
            workers[i] = std::thread([&,i] {
                @autoreleasepool {
                    if (!acquire) live[i] = nil;
                    else if (placement) live[i] = [h newBufferWithLength:page-3 options:0 offset:(i%8)*page];
                    else live[i] = [h newBufferWithLength:page-3 options:0];
                }
            });
        for (auto &worker : workers) worker.join();
    };
    for (unsigned n = 0; n < 8; ++n) {
        contend(true);
        std::set<uintptr_t> addresses;
        for (size_t i=0; i<live.size(); ++i) {
            auto b = live[i];
            if (placement) CHECK(b && b.heapOffset == (i%8)*page && b.backing == live[i%8].backing);
            if (!b) continue;
            CHECK((placement || !b.heapOffset) && b.contents && !(uintptr_t(b.contents) % page));
            CHECK(addresses.insert(uintptr_t(b.contents)).second || placement);
        }
        CHECK(addresses.size() == 8 && *addresses.rbegin() - *addresses.begin() == 7*page);
        CHECK(h.usedSize == h.size && f.device.currentAllocatedSize == h.size);
        contend(false);
        CHECK(!h.usedSize && f.wire->imports.empty() && f.device.currentAllocatedSize == h.size);
    }
    CHECK(f.wire->attempts == 64 && f.wire->released == 64);
}

void sharedHeapSnapshots()
{
    for (bool writer : {false,true}) {
        Fixture f;
        auto h = [f.device newHeapWithDescriptor:descriptor(page)];
        auto imported = [h newBufferWithLength:64 options:0];
        auto owned = [f.device newBufferWithLength:64 options:0];
        CHECK(imported && owned);
        auto src = writer ? owned : imported;
        auto dst = writer ? imported : owned;
        std::memset(src.contents,0x2c,64);
        Session::Ticket ticket;
        f.submit(src.backing,dst.backing,ticket);
        f.wire->grant(1);
        Session::Batch batch(*f.session);
        uint32_t arg = 0;
        CHECK(batch.readIndirect(src.backing,0,arg) && arg == 0x2c2c2c2c);
        CHECK(f.wire->events.waits == 1);
        f.retire(ticket);
        CHECK(!std::memcmp(src.contents,dst.contents,64));
    }
    std::puts("PASS heap read and conservative imported writer retirement");
}

void ordering(unsigned mode)
{
    Fixture f;
    auto h = [f.device newHeapWithDescriptor:descriptor(page*2)];
    auto h2 = mode == 4 ? [f.device newHeapWithDescriptor:descriptor(page)] : h;
    auto a = [h newBufferWithLength:64 options:0];
    auto b = [h2 newBufferWithLength:64 options:0];
    auto x = [f.device newBufferWithLength:64 options:0];
    auto y = [f.device newBufferWithLength:64 options:0];
    CHECK(a && b && x && y && a.gpuAddress != b.gpuAddress);
    std::memset(a.contents,0x55,64);
    std::memset(b.contents,0x66,64);
    std::memset(x.contents,0x77,64);
    std::memset(y.contents,0x88,64);
    bool firstWrites = mode != 1 && mode != 3;
    bool secondWrites = mode != 0 && mode != 3;
    Session::Ticket one, two;
    f.submit(firstWrites ? x.backing : a.backing,firstWrites ? a.backing : x.backing,one);
    auto *src = secondWrites ? y.backing : b.backing;
    auto *dst = secondWrites ? b.backing : y.backing;
    if (mode < 3) {
        // There is no other owner of the first wait. Only a dependency
        // on the heap can make the second submit drive retirement.
        std::thread worker([&] { f.submit(src,dst,two); });
        f.wire->awaitWait();
        CHECK(f.wire->submissions() == 1);
        f.wire->grant(2);
        worker.join();
    } else {
        // Read/read sharing and independent heaps should overlap.
        f.wire->grant(2);
        f.submit(src,dst,two);
        CHECK(f.wire->submissions() == 2 && !f.wire->events.waits);
    }
    f.retire(two);
    f.retire(one);
    CHECK(!std::memcmp(x.contents,a.contents,64) && !std::memcmp(y.contents,b.contents,64));
}

// The transport has accepted neither a fence nor the next command. Keep
// the session busy until both pure sizing operations return. A capability
// lookup on the queue lock would otherwise wait behind unrelated draws.
void sizeQueriesDuringSubmit()
{
    Fixture f;
    auto a = [f.device newBufferWithLength:64 options:0];
    auto b = [f.device newBufferWithLength:64 options:0];
    CHECK(a && b);
    const auto expected = [f.device heapTextureSizeAndAlignWithDescriptor:texture()];
    CHECK(expected.size && expected.align);
    auto &w = *f.wire;
    Session::Ticket ticket;
    w.holdSubmit = true;
    std::thread worker([&] { @autoreleasepool { f.submit(a.backing,b.backing,ticket); } });
    {
        std::unique_lock<std::mutex> guard(w.lock);
        CHECK(w.progress.wait_for(guard,std::chrono::seconds(5),[&] { return w.inSubmit; }));
    }
    std::thread reader([&] { @autoreleasepool {
        for (unsigned i = 0; i < 128; ++i) {
            auto image = [f.device heapTextureSizeAndAlignWithDescriptor:texture()];
            auto buffer = [f.device heapBufferSizeAndAlignWithLength:page + i options:0];
            CHECK(image.size == expected.size && image.align == expected.align);
            CHECK(buffer.size == (i ? 2*page : page) && buffer.align == page);
        }
        std::lock_guard<std::mutex> guard(w.lock);
        w.queriesDone = true;
        w.progress.notify_all();
    } });
    bool overlap;
    {
        std::unique_lock<std::mutex> guard(w.lock);
        overlap = w.progress.wait_for(guard,std::chrono::seconds(3),[&] { return w.queriesDone; });
        w.holdSubmit = false;
        w.progress.notify_all();
    }
    reader.join();
    worker.join();
    CHECK(overlap);
    CHECK(f.session->close() == kIOReturnBusy);
    CHECK([f.device heapTextureSizeAndAlignWithDescriptor:texture()].size == expected.size);
    w.grant(1);
    f.retire(ticket);
    Fixture closed;
    CHECK(!closed.session->close());
    CHECK(![closed.device heapBufferSizeAndAlignWithLength:64 options:0].size);
    CHECK(![closed.device heapTextureSizeAndAlignWithDescriptor:texture()].size);
    std::puts("PASS 256 heap queries while Submit held, busy close and closed device");
}

void retirement()
{
    Fixture f;
    auto h = [f.device newHeapWithDescriptor:descriptor(page)];
    auto source = [f.device newBufferWithLength:64 options:0];
    Session::Ticket ticket;
    @autoreleasepool {
        auto a = [h newBufferWithLength:64 options:0];
        CHECK(a);
        f.submit(source.backing,a.backing,ticket);
    }
    CHECK(h.usedSize == page && ![h newBufferWithLength:64 options:0] && !f.wire->released);
    f.wire->grant(1);
    f.retire(ticket);
    CHECK(!h.usedSize && f.wire->released == 1);
    auto next = [h newBufferWithLength:64 options:0];
    CHECK(next && !next.heapOffset && next.contents);
    CHECK(source.contents);
}

void failure(NSString *mode)
{
    Fixture f;
    auto h = [f.device newHeapWithDescriptor:descriptor(page*2)];
    CHECK(h);
    const bool lost = [mode isEqualToString:@"lost"];
    if (lost) {
        auto desc = descriptor(page);
        desc.type = MTLHeapTypePlacement;
        auto placed = [f.device newHeapWithDescriptor:desc];
        auto live = [placed newTextureWithDescriptor:texture() offset:0];
        CHECK(live && f.wire->attempts == 1);
        f.wire->fault = Wire::Lost;
        CHECK(![h newBufferWithLength:64 options:0]);
        CHECK(![placed newTextureWithDescriptor:texture() offset:0] && live.backing);
    } else if ([mode isEqualToString:@"free"]) {
        f.wire->fault = Wire::Free;
        @autoreleasepool {
            auto a = [h newBufferWithLength:64 options:0];
            CHECK(a && a.contents);
        }
    } else {
        CHECK([mode isEqualToString:@"timeout"]);
        f.wire->fault = Wire::Timeout;
        @autoreleasepool {
            auto a = [h newBufferWithLength:64 options:0];
            auto b = [f.device newBufferWithLength:64 options:0];
            Session::Ticket ticket;
            f.submit(a.backing,b.backing,ticket);
            f.wire->grant(1);
            Completion done;
            CHECK(f.session->retire(ticket,done) && !done.retired);
            CHECK(a && b);
        }
    }
    CHECK(h.usedSize == page && ![h newBufferWithLength:64 options:0] && h.usedSize == page);
    CHECK(![h maxAvailableSizeWithAlignment:page]);
    CHECK(![f.device heapBufferSizeAndAlignWithLength:64 options:0].size);
    CHECK(![f.device heapBufferSizeAndAlignWithLength:64 options:MTLResourceStorageModePrivate].size);
    CHECK(![f.device heapTextureSizeAndAlignWithDescriptor:texture()].size);
    CHECK(f.wire->attempts == (lost ? 2u : 1u) && !f.wire->released);
    std::printf("PASS heap quarantine %s\n",mode.UTF8String);
}

void privateHeaps()
{
    auto privateDesc = [&](size_t bytes, MTLHeapType type = MTLHeapTypeAutomatic,
                           MTLHazardTrackingMode hazard = MTLHazardTrackingModeTracked) {
        auto d = [MTLHeapDescriptor new];
        d.storageMode = MTLStorageModePrivate;
        d.hazardTrackingMode = hazard;
        d.type = type;
        d.size = bytes;
        return d;
    };
    auto privateTexDesc = [&](MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
        auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        t.storageMode = MTLStorageModePrivate;
        t.usage = usage;
        return t;
    };
    auto throwsInvalid = [](void (^block)()) {
        bool caught = false;
        @try { block(); } @catch (NSException *e) { caught = [e.name isEqualToString:NSInvalidArgumentException]; }
        CHECK(caught);
    };

    // 1. RenderBox exact sequence: Private Tracked Automatic heap (options=0x220),
    //    size query -> heap creation -> texture creation across RenderBox formats ->
    //    GPU render pass clear + blit readback to Shared texture.
    {
        Fixture f;
        f.wire->allowGraphics = true;
        Device d = f.device;
        struct FormatCase { MTLPixelFormat fmt; MTLTextureUsage usage; };
        const FormatCase cases[] = {
            {MTLPixelFormatBGRA8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                       MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView},
            {MTLPixelFormatRGBA8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                       MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView},
            {MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
                                        MTLTextureUsageShaderWrite},
            {MTLPixelFormatR8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {MTLPixelFormatRG8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {MTLPixelFormatA8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
            {MTLPixelFormatDepth32Float, MTLTextureUsageRenderTarget},
            {MTLPixelFormatDepth32Float_Stencil8, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead},
        };
        size_t totalPlan = 0;
        for (const auto &c : cases) {
            auto td = privateTexDesc(c.fmt, 64, 64, c.usage);
            auto plan = [d heapTextureSizeAndAlignWithDescriptor:td];
            CHECK(plan.size && !(plan.size % page) && plan.align == page);
            totalPlan += plan.size;
        }
        auto hd = privateDesc(totalPlan + 4*page, MTLHeapTypeAutomatic, MTLHazardTrackingModeTracked);
        CHECK(hd.resourceOptions == 0x220);
        @autoreleasepool {
            auto heap = [d newHeapWithDescriptor:hd];
            CHECK(heap && heap.storageMode == MTLStorageModePrivate &&
                  heap.hazardTrackingMode == MTLHazardTrackingModeTracked &&
                  heap.resourceOptions == 0x220 && heap.size >= totalPlan && !heap.usedSize);
            CHECK(d.currentAllocatedSize == heap.size && f.wire->imports.empty());
            size_t expectedUsed = 0;
            xMetalTexture *bgraTex = nil;
            NSMutableArray *live = [NSMutableArray array];
            for (const auto &c : cases) {
                auto td = privateTexDesc(c.fmt, 64, 64, c.usage);
                auto plan = [d heapTextureSizeAndAlignWithDescriptor:td];
                auto tex = [heap newTextureWithDescriptor:td];
                CHECK(tex && tex.heap == heap && !tex.heapOffset && !tex.buffer &&
                      tex.storageMode == MTLStorageModePrivate &&
                      tex.hazardTrackingMode == MTLHazardTrackingModeTracked &&
                      tex.pixelFormat == c.fmt && tex.usage == c.usage &&
                      tex.allocatedSize == plan.size);
                expectedUsed += plan.size;
                CHECK(heap.usedSize == expectedUsed && d.currentAllocatedSize == heap.size);
                if (c.fmt == MTLPixelFormatBGRA8Unorm) bgraTex = tex;
                [live addObject:tex];
            }
            CHECK(bgraTex);
            auto view = [bgraTex newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB];
            CHECK(view && view.heap == heap && !view.heapOffset && view.storageMode == MTLStorageModePrivate);
            __block uint32_t pixel = 0;
            throwsInvalid(^{ [bgraTex getBytes:&pixel bytesPerRow:4 fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0]; });
            throwsInvalid(^{ [bgraTex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&pixel bytesPerRow:4]; });
            // Render pass (clear -> store) + blit copy to Shared texture.
            auto sharedDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:64 height:64 mipmapped:NO];
            sharedDesc.storageMode = MTLStorageModeShared;
            sharedDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            auto sharedTex = [d newTextureWithDescriptor:sharedDesc];
            CHECK(sharedTex);
            auto q = [d newCommandQueue];
            auto cmd = [q commandBuffer];
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = bgraTex;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionStore;
            rp.clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc endEncoding];
            auto blit = [cmd blitCommandEncoder];
            CHECK(blit);
            [blit copyFromTexture:bgraTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(64,64,1) toTexture:sharedTex destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
            f.wire->grant(2);
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && f.wire->graphicsIBs == 2);
            // Cross-storage and cross-hazard rejections on Private Tracked heap.
            CHECK(![heap newBufferWithLength:64 options:MTLResourceStorageModeShared]);
            CHECK(![heap newBufferWithLength:64 options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked]);
            CHECK(![heap newTextureWithDescriptor:texture()]);
            // Private buffer GPU roundtrip: Shared -> Private heap buffer -> Shared.
            auto pbuf = [heap newBufferWithLength:page+12 options:MTLResourceStorageModePrivate];
            auto pbufTracked = [heap newBufferWithLength:page options:0x220];
            CHECK(pbuf && pbufTracked && !pbuf.contents && !pbufTracked.contents &&
                  pbuf.storageMode == MTLStorageModePrivate &&
                  pbuf.hazardTrackingMode == MTLHazardTrackingModeTracked &&
                  pbuf.heap == heap && !pbuf.heapOffset);
            auto src = [d newBufferWithLength:page+12 options:0];
            auto dst = [d newBufferWithLength:page+12 options:0];
            std::memset(src.contents, 0x5c, src.length);
            std::memset(dst.contents, 0x00, dst.length);
            f.wire->grant(2);
            transfer(d, src, pbuf, src.length);
            transfer(d, pbuf, dst, dst.length);
            CHECK(!std::memcmp(src.contents, dst.contents, src.length));
            CHECK(f.wire->imports.empty() && !f.wire->attempts);
        }
        CHECK(!d.currentAllocatedSize);
    }

    // 2. Hazard tracking modes: Default -> Untracked (0x120 / 0x100), Tracked serializes,
    //    Untracked allows independent suballocations on the same heap to overlap in flight.
    {
        Fixture f;
        Device d = f.device;
        auto defaultPrivate = [d newHeapWithDescriptor:privateDesc(page*4, MTLHeapTypeAutomatic, MTLHazardTrackingModeDefault)];
        CHECK(defaultPrivate && defaultPrivate.storageMode == MTLStorageModePrivate &&
              defaultPrivate.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              defaultPrivate.resourceOptions == (MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked));
        auto defaultSharedDesc = descriptor(page*2);
        defaultSharedDesc.hazardTrackingMode = MTLHazardTrackingModeDefault;
        auto defaultShared = [d newHeapWithDescriptor:defaultSharedDesc];
        CHECK(defaultShared && defaultShared.storageMode == MTLStorageModeShared &&
              defaultShared.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              defaultShared.resourceOptions == (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked));
        CHECK(defaultShared.unfilteredResourceOptions == defaultSharedDesc.resourceOptions);
        CHECK(![defaultPrivate newBufferWithLength:64 options:0x220]);
        auto u1 = [defaultPrivate newBufferWithLength:64 options:MTLResourceStorageModePrivate];
        auto u2 = [defaultPrivate newBufferWithLength:64 options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        auto x = [d newBufferWithLength:64 options:0];
        auto y = [d newBufferWithLength:64 options:0];
        CHECK(u1 && u2 && u1.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              u2.hazardTrackingMode == MTLHazardTrackingModeUntracked);
        Session::Ticket t1, t2;
        f.submit(x.backing, u1.backing, t1);
        f.wire->grant(2);
        f.submit(y.backing, u2.backing, t2);
        CHECK(f.wire->submissions() == 2 && !f.wire->events.waits);
        f.retire(t2);
        f.retire(t1);

        // Tracked Private heap MUST serialize distinct suballocations on the same heap.
        Fixture ft;
        auto trackedPrivate = [ft.device newHeapWithDescriptor:privateDesc(page*2, MTLHeapTypeAutomatic, MTLHazardTrackingModeTracked)];
        auto p1 = [trackedPrivate newBufferWithLength:64 options:MTLResourceStorageModePrivate];
        auto p2 = [trackedPrivate newBufferWithLength:64 options:MTLResourceStorageModePrivate];
        auto s1 = [ft.device newBufferWithLength:64 options:0];
        auto s2 = [ft.device newBufferWithLength:64 options:0];
        CHECK(p1 && p2 && s1 && s2);
        Session::Ticket one, two;
        ft.submit(s1.backing, p1.backing, one);
        std::thread worker([&] { ft.submit(s2.backing, p2.backing, two); });
        ft.wire->awaitWait();
        CHECK(ft.wire->submissions() == 1);
        ft.wire->grant(2);
        worker.join();
        ft.retire(two);
        ft.retire(one);
    }

    // 3. Private Placement heap: exact buffer/texture aliasing, cross-kind rejection,
    //    partial overlap rejection, purgeable transitions.
    {
        Fixture f;
        Device d = f.device;
        auto td = privateTexDesc(MTLPixelFormatBGRA8Unorm, 32, 32, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        auto tplan = [d heapTextureSizeAndAlignWithDescriptor:td];
        const size_t heapBytes = tplan.size + 4*page;
        @autoreleasepool {
            auto h = [d newHeapWithDescriptor:privateDesc(heapBytes, MTLHeapTypePlacement, MTLHazardTrackingModeTracked)];
            CHECK(h && h.type == MTLHeapTypePlacement && h.storageMode == MTLStorageModePrivate);
            CHECK(![h newBufferWithLength:64 options:MTLResourceStorageModePrivate]);
            CHECK(![h newTextureWithDescriptor:td]);
            auto b = [h newBufferWithLength:2*page options:MTLResourceStorageModePrivate offset:page];
            CHECK(b && !b.contents && b.heapOffset == page && h.usedSize == 2*page);
            CHECK(![h newBufferWithLength:page options:MTLResourceStorageModePrivate offset:page]);
            CHECK(![h newBufferWithLength:2*page options:MTLResourceStorageModePrivate offset:2*page]);
            auto balias = [h newBufferWithLength:2*page options:0x220 offset:page];
            CHECK(balias && balias != b && balias.backing == b.backing && balias.heapOffset == page &&
                  h.usedSize == 2*page);
            auto t = [h newTextureWithDescriptor:td offset:3*page];
            auto talias = [h newTextureWithDescriptor:td offset:3*page];
            CHECK(t && talias && t != talias && t.backing == talias.backing && t.heapOffset == 3*page);
            // Cross-kind alias (buffer at same offset/length as privateImage texture) MUST be rejected.
            CHECK(![h newBufferWithLength:t.backing->length() options:MTLResourceStorageModePrivate offset:3*page]);
            CHECK(h.usedSize == 2*page + tplan.size && d.currentAllocatedSize == heapBytes);
            CHECK([h setPurgeableState:MTLPurgeableStateVolatile] == MTLPurgeableStateNonVolatile);
            b = nil; balias = nil; t = nil; talias = nil;
            CHECK(!h.usedSize);
            CHECK([h setPurgeableState:MTLPurgeableStateNonVolatile] == MTLPurgeableStateEmpty);
        }
        CHECK(!d.currentAllocatedSize);
    }

    // 4. Private heap BoFree failure quarantine keeps slot occupied and poisons sizing.
    {
        Fixture f;
        auto h = [f.device newHeapWithDescriptor:privateDesc(page*2)];
        CHECK(h);
        f.wire->failPrivateFree = true;
        @autoreleasepool {
            auto b = [h newBufferWithLength:64 options:MTLResourceStorageModePrivate];
            CHECK(b && !b.contents && h.usedSize == page);
        }
        CHECK(h.usedSize == page && ![h newBufferWithLength:64 options:MTLResourceStorageModePrivate]);
        CHECK(![h maxAvailableSizeWithAlignment:page]);
        CHECK(![f.device heapBufferSizeAndAlignWithLength:64 options:MTLResourceStorageModePrivate].size);
    }
    std::puts("PASS private automatic/placement heaps, RenderBox 0x220 textures, render+blit, hazard tracking and quarantine");
}
#endif
}

int main(int argc, char **argv)
{
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        (void)argv;
        CHECK(argc == 1);
        reference(MTLCreateSystemDefaultDevice());
        placedReference(MTLCreateSystemDefaultDevice());
#else
        if (argc == 2) {
            failure([NSString stringWithUTF8String:argv[1]]);
            return 0;
        }
        CHECK(argc == 1);
        {
            Fixture f;
            f.wire->grant(3);
            @autoreleasepool { reference(f.device); }
            @autoreleasepool { placedReference(f.device); }
        }
        ranges();
        heapCapacity();
        wiredPlacement();
        placementReuse();
        placement();
        pressure(false);
        pressure(true);
        for (unsigned i = 0; i < 5; ++i) ordering(i);
        sharedHeapSnapshots();
        sizeQueriesDuringSubmit();
        retirement();
        privateHeaps();
        std::puts("PASS 384 concurrent attempts, same-heap RAW/WAR/WAW, read sharing, independent heaps and retirement");
#endif
    }
    return 0;
}
