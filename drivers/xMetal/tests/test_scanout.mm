// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <TargetConditionals.h>
#import "../xMetalScanout.hpp"
#include "../GopFramebuffer/NativeGOPWire.h"
#include "../GopFramebuffer/NativeHalfCodes.h"
#include <sys/mman.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <vector>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
#else
#import "system_surface_fixture.hpp"
#import "../xMetalIOSurface.h"
#import "../xMetalRender.h"
#import "TimelineChannel.hpp"
#include "A840ImageLayout.hpp"
#include "A840Compute.hpp"
#include "../NativeCompute.hpp"
#import "../RecordedWork.hpp"
#include <array>
#include <thread>
#include <time.h>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (ScanoutTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalTexture (ScanoutTesting)
- (Buffer *)backing;
@end
@protocol ScanoutDisplayFramebuffer
- (void)setFramebufferOnly:(BOOL)value;
- (void)setIsDrawable:(BOOL)value;
@end
#endif

// Synthetic PosterUIFoundation class to verify ATX -> PNG ObjC runtime redirection on host.
@interface PUIImageOnDiskFormat : NSObject
+ (NSString *)png;
+ (NSString *)defaultATX;
+ (NSString *)atxWithBlockSize:(NSUInteger)blockSize twiddling:(BOOL)twiddling;
@end

@implementation PUIImageOnDiskFormat
+ (NSString *)png { return @"PNG"; }
+ (NSString *)defaultATX { return @"ATX_DEFAULT"; }
+ (NSString *)atxWithBlockSize:(NSUInteger)blockSize twiddling:(BOOL)twiddling
{
    (void)blockSize;
    (void)twiddling;
    return @"ATX_BLOCK";
}
@end

namespace {

size_t roundUpPage(size_t n)
{
    const size_t page = static_cast<size_t>(getpagesize());
    return (n + page - 1) & ~(page - 1);
}

struct MappedPages {
    void *base = nullptr;
    size_t bytes = 0;

    explicit MappedPages(size_t minBytes) : bytes(roundUpPage(minBytes))
    {
        base = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK(base != MAP_FAILED && base != nullptr);
    }
    ~MappedPages()
    {
        if (base) CHECK(munmap(base, bytes) == 0);
    }
    MappedPages(const MappedPages &) = delete;
    MappedPages &operator=(const MappedPages &) = delete;
};

void testTimingWindow()
{
    using namespace xmetal::scanout;
    TimingWindow window;
    TimingWindow::Report r{};
    Diagnostics d{};
    d.path="encoded_cs";
    d.commitNs=2000;
    d.waitNs=3000;
    CHECK(!window.record(d,4999,r));
    d.status=kIOReturnBadArgument;
    CHECK(!window.record(d,8000,r));
    d.status=kIOReturnSuccess;
    CHECK(!window.record(d,UINT64_MAX,r));
    for (unsigned i=120; i; --i) {
        d.waitNs=i*1000;
        CHECK(window.record(d,(i+12)*1000,r) == (i==1));
    }
    CHECK(!strcmp(r.path,"encoded_cs") && r.client.mean==72 && r.client.p50==72 &&
          r.client.p90==120 && r.client.p95==126 && r.client.p99==131 && r.client.peak==132);
    CHECK(r.wait.mean==60 && r.wait.p99==119 && r.commit.mean==2 && r.other.p95==10);
    for (unsigned i=0; i<120; ++i) {
        if (i==3) d.path="convert_fs";
        CHECK(window.record(d,4000,r)==(i==119));
    }
    CHECK(!strcmp(r.path,"mixed") && r.client.p50==4 && r.other.peak==1);
    CHECK(!r.measured);

    auto &p = d.parts;
    // The worker can run before commit returns. Clip to the actual wait
    // interval and round cumulative boundaries, preserving the total.
    p.split(1000,5000,13341,{1500,2200,5050,6560,8225,9565,11200});
    const std::array<uint32_t,8> expected{0,0,0,1,2,1,2,2};
    CHECK(p.valid && p.us==expected && !p.retirementValid);
    p.split(1000,5000,13341,{1500,2200,5050,6560,8225,9565,11200},10490);
    CHECK(p.valid && p.us==expected && p.retirementValid && p.relockUs==1 && !p.cleanupValid);
    p.split(1000,5000,13341,{1500,2200,5050,6560,8225,9565,11200},10490,{10500,10999,11000});
    CHECK(p.cleanupValid && p.cleanupUs[0]==0 && p.cleanupUs[1]==0 &&
          p.cleanupUs[2]==1 && p.cleanupUs[3]==0);
    using Detail = std::array<uint64_t,3>;
    for (auto bad : {Detail{0,10999,11000},Detail{10489,10999,11000},
                     Detail{10600,10500,11000},Detail{10600,10999,11201}}) {
        p.split(1000,5000,13341,{1500,2200,5050,6560,8225,9565,11200},10490,bad);
        CHECK(p.valid && p.us==expected && p.retirementValid && !p.cleanupValid);
    }
    p.split(1000,5000,13341,{1000,2000,3000,4000,4000,4100,7300},4200,{4300,5800,6200});
    CHECK(p.cleanupValid && !p.relockUs && !p.cleanupUs[0] && !p.cleanupUs[1] &&
          p.cleanupUs[2]==1 && p.cleanupUs[3]==1);
    for (auto bad : {0u,9564u,11201u}) {
        p.split(1000,5000,13341,{1500,2200,5050,6560,8225,9565,11200},bad);
        CHECK(p.valid && p.us==expected && !p.retirementValid && !p.relockUs);
    }
    p.split(1000,5000,13341,{1000,2000,3000,4000,4000,4100,4200},4200);
    CHECK(p.valid && p.retirementValid && !p.relockUs && !p.us[6]);
    p.split(1000,5000,13341,{1000,2000,3000,4000,4000,4100,4200});
    CHECK(p.valid && !p.us[5] && p.us[7]==8);
    for (auto bad : {0u,999u,1500u,4001u,10100u}) {
        p.split(1000,2000,10000,{1000,2000,bad,4000,5000,6000,7000});
        CHECK(!p.valid && !p.us[7]);
    }
    p.split(1000,2000,UINT64_MAX,{1000,2000,3000,4000,5000,6000,7000});
    CHECK(!p.valid);
    p.split(1000,2000,6999,{1000,2000,3000,4000,5000,6000,7000});
    CHECK(!p.valid);

    d.path="encoded_cs";
    d.commitNs=1000;
    for (unsigned group=0; group<3; ++group) {
        for (unsigned i=1; i<=120; ++i) {
            const uint64_t finish = 30000+i*1000;
            d.waitNs=finish-2000;
            p.split(1000,2000,finish,{3000,5000,8000,12000,17000,23000,30000});
            if (group==1 && i==5) p.valid=false;
            if (group==1 && i==6) ++p.us[3];
            CHECK(window.record(d,finish-1000,r)==(i==120));
        }
        CHECK(r.wait.mean==88 && r.wait.p95==142);
        CHECK(r.measured==(group==1 ? 118u : 120u));
        for (unsigned i=0; i<8; ++i) {
            CHECK(r.parts[i].mean==(group==1 ? 0u : i==7 ? 60u : i+1));
            CHECK(r.parts[i].p95==(group==1 ? 0u : i==7 ? 114u : i+1));
        }
        CHECK(!r.retirementMeasured);
    }
    for (unsigned group=0; group<3; ++group) {
        for (unsigned i=1; i<=120; ++i) {
            d.waitNs=150000;
            p.split(1000,2000,152000,{3000,5000,8000,12000,17000,23000,143000},23000+i*1000);
            CHECK(p.valid && p.retirementValid && p.relockUs==i && p.us[6]==120);
            if (group==1 && i==1) p.retirementValid=false;
            if (group==1 && i==2) p.relockUs=121;
            CHECK(window.record(d,151000,r)==(i==120));
        }
        CHECK(r.measured==120 && r.parts[6].mean==120 && r.parts[6].p95==120);
        CHECK(r.retirementMeasured==(group==1 ? 118u : 120u));
        CHECK(r.relock.mean==(group==1 ? 0u : 60u) && r.relock.p95==(group==1 ? 0u : 114u));
        CHECK(r.cleanup.mean==(group==1 ? 0u : 59u) && r.cleanup.p95==(group==1 ? 0u : 113u));
        CHECK(!r.cleanupMeasured);
    }
    for (unsigned group=0; group<3; ++group) {
        for (unsigned i=1; i<=120; ++i) {
            d.waitNs=180000;
            p.split(1000,2000,182000,{3000,5000,8000,12000,17000,23000,173000},
                    24000,{24000+i*1000,28000+i*1000,36000+i*1000});
            CHECK(p.valid && p.retirementValid && p.cleanupValid && p.relockUs==1);
            CHECK(p.cleanupUs[0]==i && p.cleanupUs[1]==4 && p.cleanupUs[2]==8 &&
                  p.cleanupUs[3]==137-i && p.us[6]==150);
            if (group==1 && i==4) p.cleanupValid=false;
            if (group==1 && i==9) p.cleanupUs[1]=UINT32_MAX;
            CHECK(window.record(d,181000,r)==(i==120));
        }
        CHECK(r.measured==120 && r.retirementMeasured==120 && r.cleanup.mean==149);
        CHECK(r.cleanupMeasured==(group==1 ? 118u : 120u));
        CHECK(r.detail[0].mean==(group==1 ? 0u : 60u) && r.detail[0].p95==(group==1 ? 0u : 114u));
        CHECK(r.detail[1].mean==(group==1 ? 0u : 4u) && r.detail[2].p95==(group==1 ? 0u : 8u));
        CHECK(r.detail[3].mean==(group==1 ? 0u : 76u) && r.detail[3].p95==(group==1 ? 0u : 130u));
    }
}

void testBootArgParser()
{
    using xmetal::scanout::bootArgPresent;
    CHECK(bootArgPresent("fb-gpu=1", "fb-gpu=1"));
    CHECK(bootArgPresent("debug=0x8 fb-gpu=1 fb-bgra=1", "fb-gpu=1"));
    CHECK(bootArgPresent("debug=0x8 fb-gpu=1 fb-bgra=1", "fb-bgra=1"));
    CHECK(bootArgPresent("\tfb-bgra=1\t", "fb-bgra=1"));
    CHECK(!bootArgPresent("xfb-gpu=1", "fb-gpu=1"));
    CHECK(!bootArgPresent("fb-gpu=10", "fb-gpu=1"));
    CHECK(!bootArgPresent("fb-gpu=0", "fb-gpu=1"));
    CHECK(!bootArgPresent("", "fb-gpu=1"));
    CHECK(!bootArgPresent(nullptr, "fb-gpu=1"));
    xmetal::scanout::ReconnectPolicy retries;
    for (auto us : {50000u, 100000u, 200000u, 400000u, 800000u})
        CHECK(retries.delayUs(false) == us);
    CHECK(!retries.delayUs(false));
    CHECK(!xmetal::scanout::ReconnectPolicy{}.delayUs(true));
    CHECK(!bootArgPresent("fb-gpu=1", ""));
    CHECK(!bootArgPresent("fb-gpu=1", nullptr));
}

void testClientImages()
{
    using namespace xmetal::scanout;
    static int slot = 309, writes = 0;
    static bool disabled = false, writable = true;
    CAImageOptions api{
        [](int i) -> const char * {
            if (i == 68) return "CA_DISABLE_FRAMEBUFFER_COMPRESSION";
            if (i == 275) return "CA_DISABLE_COMPRESSED_CG_IMAGES_EXTRA";
            return i == slot ? "CA_DISABLE_COMPRESSED_CG_IMAGES" : nullptr;
        },
        [](int i) { CHECK(i == slot); return disabled; },
        [](int i, bool value) {
            CHECK(i == slot && value);
            ++writes;
            if (writable) disabled = value;
        }
    };
    for (const char *p : {"backboardd", "SpringBoardHelper", "PosterBoard", ""})
        CHECK(!std::strcmp(configureClientImages(p, api), "unrelated"));
    CHECK(!std::strcmp(configureClientImages(nullptr, api), "unrelated"));
    CHECK(!std::strcmp(configureClientImages("SpringBoard", {api.name, nullptr, api.set}), "unavailable"));
    CHECK(!std::strcmp(configureClientImages("SpringBoard", {api.name, api.get, nullptr}), "unavailable"));
    CHECK(!std::strcmp(configureClientImages("SpringBoard", {nullptr, api.get, api.set}), "unavailable"));
    CHECK(!writes);
    CHECK(!std::strcmp(configureClientImages("SpringBoard", api), "disabled"));
    CHECK(!std::strcmp(configureClientImages("SpringBoard", api), "already-disabled"));
    CHECK(disabled && writes == 1);
    disabled = writable = false;
    CHECK(!std::strcmp(configureClientImages("SpringBoard", api), "rejected"));
    slot = -1;
    CHECK(!std::strcmp(configureClientImages("SpringBoard", api), "unknown-option"));
    CHECK(!disabled && writes == 2);
    std::puts("PASS SpringBoard CGImage provider policy, exact option, scope and readback");
}

void testPosterRedirect()
{
    CHECK([[PUIImageOnDiskFormat defaultATX] isEqualToString:@"ATX_DEFAULT"]);
    CHECK([[PUIImageOnDiskFormat atxWithBlockSize:4 twiddling:YES] isEqualToString:@"ATX_BLOCK"]);
#if defined(XMETAL_DRIVER_BUNDLE) && !TARGET_OS_IOS
    // A macOS production plugin must leave the host process untouched.
    CHECK(!xmetal::scanout::redirectPosterATXFormat());
    CHECK([[PUIImageOnDiskFormat defaultATX] isEqualToString:@"ATX_DEFAULT"]);
    CHECK([[PUIImageOnDiskFormat atxWithBlockSize:4 twiddling:YES] isEqualToString:@"ATX_BLOCK"]);
#else
    CHECK(xmetal::scanout::redirectPosterATXFormat());
    CHECK([[PUIImageOnDiskFormat defaultATX] isEqualToString:@"PNG"]);
    CHECK([[PUIImageOnDiskFormat atxWithBlockSize:4 twiddling:YES] isEqualToString:@"PNG"]);
    CHECK([[PUIImageOnDiskFormat atxWithBlockSize:8 twiddling:NO] isEqualToString:@"PNG"]);
    // Idempotent on repeat calls.
    CHECK(xmetal::scanout::redirectPosterATXFormat());
    CHECK([[PUIImageOnDiskFormat defaultATX] isEqualToString:@"PNG"]);
#endif
}

void verifyEmbeddedLibrary(id<MTLDevice> device)
{
    size_t libBytes = 0;
    const void *libPtr = xmetal::scanout::embeddedMetallib(&libBytes);
    CHECK(libPtr != nullptr && libBytes > 0);

    dispatch_data_t data = dispatch_data_create(libPtr, libBytes, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithData:data error:&error];
    CHECK(lib != nil && error == nil);

    for (NSString *name in @[@"scanout_opaque", @"scanout_opaque_vec4"]) {
        id<MTLFunction> fn = [lib newFunctionWithName:name];
        CHECK(fn != nil);
        error = nil;
        id<MTLComputePipelineState> cps = [device newComputePipelineStateWithFunction:fn error:&error];
        CHECK(cps != nil && error == nil);
        CHECK(cps.maxTotalThreadsPerThreadgroup >= 64);
    }

    id<MTLFunction> strided = [lib newFunctionWithName:@"scanout_opaque_strided"];
    CHECK(strided != nil);
#if defined(XMETAL_APPLE_REFERENCE)
    error = nil;
    id<MTLComputePipelineState> stridedCps = [device newComputePipelineStateWithFunction:strided error:&error];
    CHECK(stridedCps != nil && error == nil);
#endif

    for (NSString *name in @[@"scanout_opaque_strided_vec4", @"scanout_opaque_strided_u32"]) {
        const uint32_t rowE = 318, srcE = 320, dstE = 318, rows = 2772;
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&rowE type:MTLDataTypeUInt atIndex:0];
        [cv setConstantValue:&srcE type:MTLDataTypeUInt atIndex:1];
        [cv setConstantValue:&dstE type:MTLDataTypeUInt atIndex:2];
        [cv setConstantValue:&rows type:MTLDataTypeUInt atIndex:3];
        error = nil;
        id<MTLFunction> spec = [lib newFunctionWithName:name constantValues:cv error:&error];
        CHECK(spec != nil && error == nil);
#if !defined(XMETAL_APPLE_REFERENCE)
        error = nil;
        CHECK(![device newComputePipelineStateWithFunction:spec error:&error] && error);
        id<MTLComputePipelineState> sp = xmetal::scanout::stridedPipeline(spec);
        CHECK(sp != nil && sp.maxTotalThreadsPerThreadgroup == 64);
        error = nil;
        CHECK(![device newComputePipelineStateWithFunction:spec error:&error] && error);
#else
        error = nil;
        id<MTLComputePipelineState> sp = [device newComputePipelineStateWithFunction:spec error:&error];
        CHECK(sp != nil && error == nil && sp.maxTotalThreadsPerThreadgroup >= 64);
#endif
    }
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(!xmetal::scanout::stridedPipeline([lib newFunctionWithName:@"scanout_opaque"]));
    CHECK(!xmetal::scanout::stridedPipeline([lib newFunctionWithName:@"scanout_encoded"]));
#endif

    id<MTLFunction> packed = [lib newFunctionWithName:@"scanout_encoded"];
    CHECK(packed != nil);
#if !defined(XMETAL_APPLE_REFERENCE)
    // Neither a public request nor a public cache hit can expose this
    // private narrowing grid. The other two scanout kernels stay public.
    CHECK(![device newComputePipelineStateWithFunction:packed error:&error] && error);
    CHECK(xmetal::scanout::encodedPipeline(packed));
    error = nil;
    CHECK(![device newComputePipelineStateWithFunction:packed error:&error] && error);
    CHECK(!xmetal::scanout::encodedPipeline([lib newFunctionWithName:@"scanout_opaque"]));
#else
    CHECK([device newComputePipelineStateWithFunction:packed error:&error]);
#endif

    id<MTLFunction> vs = [lib newFunctionWithName:@"scanout_vs"];
    CHECK(vs != nil);
    for (NSString *name in @[@"scanout_convert_fs", @"scanout_opaque_fs"]) {
        id<MTLFunction> fs = [lib newFunctionWithName:name];
        CHECK(fs != nil);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        error = nil;
#if defined(XMETAL_APPLE_REFERENCE)
        pd.vertexFunction = vs;
        pd.fragmentFunction = fs;
        id<MTLRenderPipelineState> rps = [device newRenderPipelineStateWithDescriptor:pd error:&error];
#else
        id<MTLRenderPipelineState> rps = (id<MTLRenderPipelineState>)[(xMetalDevice *)device
            newRenderPipelineStateWithDescriptor:pd
                                  vertexFunction:(xMetalFunction *)vs
                                fragmentFunction:(xMetalFunction *)fs
                                           error:&error];
#endif
        CHECK(rps != nil && error == nil);
    }
}

#if !defined(XMETAL_APPLE_REFERENCE)
struct PM4Capture {
    std::map<unsigned, uint32_t> regs;
    unsigned computeDispatches = 0;
    std::vector<uint32_t> computeGroupsX;
    struct Grid { uint64_t src, dst; uint32_t readWords, writeWords; };
    std::vector<Grid> grids;
    unsigned drawCalls = 0;
    unsigned lastDrawSlots = 0;
    std::array<uint32_t, 16> lastSampledDesc{};
    bool sawLookupTable = false;
    bool lookupTableEncoded = false;
    bool lookupTableVerified = false;
    unsigned memcpyPackets = 0;
    uint64_t memcpyBytes = 0;

    void reset()
    {
        regs.clear();
        computeDispatches = 0;
        computeGroupsX.clear();
        grids.clear();
        drawCalls = 0;
        lastDrawSlots = 0;
        lastSampledDesc = {};
        sawLookupTable = false;
        lookupTableVerified = false;
        memcpyPackets = 0;
        memcpyBytes = 0;
    }

    void checkPacked(uint64_t src, uint64_t dst, uint32_t pixels) const
    {
        CHECK(src && dst && src != dst && pixels >= 64 && !drawCalls && !memcpyPackets && !sawLookupTable);
        CHECK(computeDispatches == 1 + unsigned(pixels%64 != 0) && grids.size() == computeDispatches);
        CHECK(computeGroupsX[0] == pixels/64);
        CHECK(grids[0].src == src && grids[0].dst == dst);
        CHECK(grids[0].readWords == (pixels&~63u)*2 && grids[0].writeWords == (pixels&~63u));
        if (pixels%64) {
            CHECK(computeGroupsX[1] == 1 && grids[1].readWords == 128 && grids[1].writeWords == 64);
            CHECK(grids[1].src + 512 == src + pixels*8 && grids[1].dst + 256 == dst + pixels*4);
        }
    }

    void inspect(HostChannel &host, uint64_t address, size_t count, unsigned depth = 0)
    {
        CHECK(depth < 3 && count && count <= 0xfffff);
        const auto *p = reinterpret_cast<const uint32_t *>(host.translate(address, count * 4, 1));
        for (size_t i = 0; i < count;) {
            const uint32_t h = p[i++];
            const unsigned type = h >> 28;
            const unsigned words = h & (type == 4 ? 127u : 16383u);
            CHECK((type == 4 || type == 7) && i + words <= count);
            if (type == 4) {
                for (unsigned j = 0; j < words; ++j) regs[((h >> 8) & 0x3ffffu) + j] = p[i + j];
            } else {
                const unsigned opcode = (h >> 16) & 127u;
                if (opcode == 0x3f) {
                    CHECK(words == 3);
                    inspect(host, p[i] | (uint64_t(p[i + 1]) << 32), p[i + 2], depth + 1);
                } else if (opcode == 0x33) {
                    // CP_EXEC_CS
                    CHECK(words == 4 && p[i + 2] == 1 && p[i + 3] == 1);
                    ++computeDispatches;
                    computeGroupsX.push_back(p[i + 1]);
                    const uint64_t addr = regs.at(0xa9f8) | (uint64_t(regs.at(0xa9f9)) << 32);
                    const auto *table = reinterpret_cast<const uint32_t *>(host.translate(addr,128,1));
                    auto base = [&](unsigned n) {
                        return table[n] | (uint64_t(table[n+1] & 0x1ffffu) << 32);
                    };
                    grids.push_back({base(0), base(16), table[2], table[18]});
                } else if (opcode == 0x38) {
                    // CP_DRAW_INDX_OFFSET
                    CHECK(words == 3 && p[i + 1] == 1 && p[i + 2] == 3);
                    ++drawCalls;
                    const unsigned slots = regs.at(0xa9a7);
                    lastDrawSlots = slots;
                    if (slots >= 1) {
                        const uint64_t descAddr = regs.at(0xa9e4) | (uint64_t(regs.at(0xa9e5)) << 32);
                        const auto *table = reinterpret_cast<const uint32_t *>(host.translate(descAddr, 80 * slots, 1));
                        std::memcpy(lastSampledDesc.data(), table, sizeof(lastSampledDesc));
                        if (slots == 2) {
                            const auto *lut = table + 16; // slot 0 = texture(0), slot 1 = lookup buffer(0)
                            CHECK((lut[1] >> 17) == 12 && lut[2] == 65536 && lut[3] == 0x158c18 && !lut[4]);
                            const uint64_t lutBase = lut[0] | (uint64_t(lut[1] & 0x1ffffu) << 32);
                            const auto *entries = reinterpret_cast<const uint16_t *>(host.translate(lutBase, 131072, 3));
                            for (uint32_t bits = 0; bits < 65536u; ++bits) {
                                CHECK(entries[bits] == native_half::code(static_cast<uint16_t>(bits), lookupTableEncoded));
                            }
                            sawLookupTable = true;
                            lookupTableVerified = true;
                        }
                    }
                } else if (opcode == 0x75) {
                    // CP_MEMCPY: word 0 is dword count.
                    CHECK(words == 5);
                    ++memcpyPackets;
                    memcpyBytes += uint64_t(p[i]) * 4;
                }
            }
            i += words;
        }
    }
};

struct ImportChannel final : Channel {
    TimelineChannel inner;
    struct CloseReport {
        CloseSignal signal;
        Events events;
        uint64_t imports = 0, freed = 0;
    };
    std::shared_ptr<CloseReport> closed;
    bool denyAllocationOnce = false;
    struct Import { uint64_t base, size, gpu; };
    std::map<uint64_t, Import> imports;
    uint64_t importCount = 0, mapCount = 0, freeCount = 0;
    uint64_t sourceBytes = 0, targetBytes = 0;
    IOReturn denyMap = 0, denyImport = 0;

    ImportChannel()
    {
        inner.host.params.flags |= NativeAdrenoParamsHostImport | NativeAdrenoParamsImportUncachedProbe;
        inner.host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        inner.host.params.max_bo_bytes = 64u << 20;
        inner.host.device.va_size = 512u << 20;
        inner.allow(256);
    }

    uint64_t gpuFor(const void *base) const
    {
        for (const auto &entry : imports)
            if (entry.second.base == uintptr_t(base)) return entry.second.gpu;
        return 0;
    }

    std::atomic<bool> slowCheck{false}, afterWait{false};
    bool serial = false;
    bool concurrentWait() const override { return !serial && inner.concurrentWait(); }
    uint64_t registryID() const override { return inner.registryID(); }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return inner.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return inner.unmap(t, a); }
    IOReturn close() override
    {
        const auto status = inner.close();
        if (closed) {
            closed->events = inner.snapshot();
            closed->imports = importCount;
            closed->freed = freeCount;
            closed->signal.signal();
        }
        return status;
    }

    IOReturn call(uint32_t kind, const void *in, size_t n, void *out, size_t bytes) override
    {
        constexpr size_t page = 4096;
        if (kind == NativeAdrenoMethodWaitFence && slowCheck.exchange(false)) afterWait = true;
        if (kind == NativeAdrenoMethodGetStatus && afterWait.exchange(false))
            std::this_thread::sleep_for(std::chrono::milliseconds(3));
        if (kind == NativeAdrenoMethodBoAlloc && std::exchange(denyAllocationOnce, false))
            return kIOReturnNoMemory;
        if (kind == NativeAdrenoMethodSetMetadata) {
            NativeAdrenoAbiMetadata v{};
            CHECK(in && n == sizeof(v) && !out && !bytes);
            std::memcpy(&v, in, n);
            CHECK(imports.count(v.handle) && !v.reserved && v.bytes == 4 && !std::memcmp(v.text, "DPUQ", 4));
            // This presenter consumes the original linear mapping.
            return kIOReturnUnsupported;
        }
        if (kind == NativeAdrenoMethodBoImport) {
            CHECK(in && n == sizeof(NativeAdrenoAbiBoImport) && out && bytes == sizeof(NativeAdrenoAbiBoAllocReply));
            NativeAdrenoAbiBoImport v{};
            std::memcpy(&v, in, sizeof(v));
            CHECK(v.address && !(v.address % page) && v.bytes && !(v.bytes % page));
            if (denyImport) return denyImport;
            const uint64_t handle = UINT64_C(0x100000000) + ++importCount;
            imports.emplace(handle, Import{v.address, v.bytes, 0});
            const NativeAdrenoAbiBoAllocReply reply{handle};
            std::memcpy(out, &reply, sizeof(reply));
            return kIOReturnSuccess;
        }
        if (kind == NativeAdrenoMethodBoMap) {
            CHECK(in && n == sizeof(NativeAdrenoAbiBoMap));
            NativeAdrenoAbiBoMap v{};
            std::memcpy(&v, in, sizeof(v));
            auto it = imports.find(v.handle);
            if (it != imports.end()) {
                CHECK(!it->second.gpu && v.iova && !(v.iova & 4095));
                if (v.permissions == 1) {
                    CHECK(v.writeback == 1 && v.shareability == 3 && !v.reserved);
                    sourceBytes = it->second.size;
                } else {
                    CHECK(v.permissions == 3 && !v.writeback && v.shareability == 2 &&
                          v.reserved == NativeAdrenoMapFlagRequireUncached);
                    targetBytes = it->second.size;
                }
                if (denyMap) return denyMap;
                ++mapCount;
                it->second.gpu = v.iova;
                CHECK(out && bytes == sizeof(NativeAdrenoAbiBoMapReply));
                const NativeAdrenoAbiBoMapReply reply{v.iova};
                std::memcpy(out, &reply, sizeof(reply));
                return kIOReturnSuccess;
            }
        }
        if (kind == NativeAdrenoMethodBoFree) {
            CHECK(in && n == sizeof(NativeAdrenoAbiBoFree));
            NativeAdrenoAbiBoFree v{};
            std::memcpy(&v, in, sizeof(v));
            auto it = imports.find(v.handle);
            if (it != imports.end()) {
                imports.erase(it);
                ++freeCount;
                return kIOReturnSuccess;
            }
        }
        return inner.call(kind, in, n, out, bytes);
    }
};

void checkWaitParts(const xmetal::scanout::Diagnostics &d)
{
    CHECK(d.parts.valid && d.parts.retirementValid && d.parts.relockUs <= d.parts.us[6]);
    uint64_t sum = 0;
    for (auto us : d.parts.us) sum += us;
    CHECK(sum == d.waitNs/1000);
}

void testSerialScanout()
{
    using namespace xmetal::scanout;
    MappedPages src(4096), dst(4096);
    PM4Capture capture;
    @autoreleasepool {
        auto channel = std::make_unique<ImportChannel>();
        auto *trace = channel.get();
        trace->serial = true;
        trace->inner.inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
            capture.inspect(h, ib.iova, ib.bytes/4);
        };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel), session));
        id<MTLDevice> device = (id<MTLDevice>)[[xMetalDevice alloc] initWithSession:session];
        CHECK(device);
        Presenter p(device, {dst.base,4096,129*4,129,1});
        FrameOffer frame{src.base,4096,129*8,129,1,1,NGP_RGBA16F_ENCODED};
        CHECK(p.ready() && p.present(frame)==PresentResult::Ok);
        checkWaitParts(p.diagnostics());
        CHECK(!p.diagnostics().parts.relockUs && !p.diagnostics().parts.cleanupValid);
        capture.checkPacked(trace->gpuFor(src.base), trace->gpuFor(dst.base), 129);
    }
}

// A retained external source is never part of the four private pages.
void testScanoutPool()
{
    using namespace xmetal::scanout;
    auto report = std::make_shared<ImportChannel::CloseReport>();
    MappedPages src(4096), dst(4096);
    @autoreleasepool {
        auto channel = std::make_unique<ImportChannel>();
        auto *trace = channel.get();
        trace->closed = report;
        auto &timeline = trace->inner;
        PM4Capture capture;
        timeline.inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
            capture.inspect(h, ib.iova, ib.bytes / 4);
        };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel), session));
        id<MTLDevice> device = (id<MTLDevice>)[[xMetalDevice alloc] initWithSession:session];
        CHECK(device);
        Events hot{};
        {
            constexpr unsigned pixels = 129;
            constexpr size_t spare = 4 * 4096;
            Presenter p(device, {dst.base, 4096, pixels*4, pixels, 1});
            CHECK(p.ready());
            FrameOffer frame{src.base, 4096, pixels*8, pixels, 1, 1, NGP_RGBA16F_ENCODED};
            auto present = [&] {
                capture.reset();
                CHECK(p.present(frame) == PresentResult::Ok);
                CHECK(!strcmp(p.diagnostics().path, "encoded_cs"));
                checkWaitParts(p.diagnostics());
                const auto &parts = p.diagnostics().parts;
                uint64_t sum = parts.relockUs;
                for (auto us:parts.cleanupUs) sum += us;
                CHECK(parts.cleanupValid && sum == parts.us[6]);
                capture.checkPacked(trace->gpuFor(src.base), trace->gpuFor(dst.base), pixels);
            };
            present();
            hot = timeline.snapshot();
            const auto size = session->allocatedSize();
            auto checkHot = [&] {
                const auto now = timeline.snapshot();
                CHECK(now.allocations == hot.allocations && now.frees == hot.frees);
                CHECK(now.maps == hot.maps && now.unmaps == hot.unmaps);
                CHECK(session->allocatedSize() == size);
            };
            // Poison unused tails, then inspect the next submission before its
            // fence can retire. Each BO is independent, GPU read-only and live.
            std::vector<uint32_t> pages;
            {
                std::lock_guard<std::mutex> guard(timeline.mutex);
                for (auto &[handle, bo] : timeline.host.bos) {
                    if (!bo.mapped || bo.permissions != 1) continue;
                    CHECK(bo.leased && bo.bytes == 4096);
                    static_cast<uint8_t *>(bo.data)[4095] = 0xf5;
                    pages.push_back(handle);
                }
                CHECK(pages.size() == 4);
                timeline.credits = 0;
            }
            std::thread waiter([&] { @autoreleasepool { present(); } });
            timeline.await(hot.submissions + 1, hot.waits + 1);
            const auto held = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            CHECK(session->close() == kIOReturnBusy);
            session->trimScanoutPages();
            checkHot();
            {
                std::lock_guard<std::mutex> guard(timeline.mutex);
                CHECK(timeline.jobs.size() == 1 && timeline.jobs.front().ibs.buffer_count == 2);
                for (auto handle : pages) {
                    const auto &bo = timeline.host.bo(handle);
                    CHECK(bo.mapped && bo.leased && bo.permissions == 1 &&
                          !static_cast<const uint8_t *>(bo.data)[4095]);
                }
            }
            const auto blocked = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - held;
            timeline.allow(256);
            waiter.join();
            // The held interval was entirely inside waitFence. A worker
            // that started early can overlap commit, before WAIT began.
            CHECK(p.diagnostics().commitNs/1000 + p.diagnostics().parts.us[5] + 2 >= blocked/1000);
            trace->slowCheck = true;
            present();
            CHECK(!trace->afterWait && !trace->slowCheck);
            CHECK(p.diagnostics().commitNs/1000 + p.diagnostics().parts.cleanupUs[0] + 2 >= 3000);
            for (unsigned i = 0; i < 19; ++i) present();
            checkHot();

            const auto imports = trace->importCount, frees = trace->freeCount;
            ++frame.mapping;
            present();
            CHECK(trace->importCount == imports + 1 && trace->freeCount == frees + 1);
            checkHot();

            // A failed pre-ring submission drops all temporary pages. The next
            // success rebuilds a bounded cache. GPU errors never fall back.
            timeline.rejectSubmission(kIOReturnUnsupported);
            CHECK(p.present(frame) == PresentResult::GpuFailed);
            CHECK(!p.diagnostics().quarantined && !p.diagnostics().fence);
            CHECK(!p.diagnostics().parts.valid);
            CHECK(session->allocatedSize() == size - spare && timeline.snapshot().frees == hot.frees + 4);
            present();
            hot = timeline.snapshot();
            checkHot();

            trace->denyAllocationOnce = true;
            std::unique_ptr<Buffer> regular;
            CHECK(!session->newBuffer(4096, regular) && regular);
            regular.reset();
            CHECK(!trace->denyAllocationOnce && session->allocatedSize() == size - spare);
            CHECK(timeline.snapshot().frees == hot.frees + 5);
            present();
            hot = timeline.snapshot();
            checkHot();
            session->trimScanoutPages();
            CHECK(session->allocatedSize() == size - spare);
            CHECK(timeline.snapshot().frees == hot.frees + 4 && timeline.snapshot().unmaps == hot.unmaps + 4);
            present();
            hot = timeline.snapshot();
            checkHot();

            // Hold the actual scanout WaitFence. A new, disjoint producer
            // may submit on the same session but cannot be retired by the
            // display receipt. Release exactly one physical fence at a time.
            {
                std::unique_ptr<Buffer> a, b;
                CHECK(!session->newBuffer(64, a) && !session->newBuffer(64, b));
                std::memset(a->contents(), 0xe7, 64);
                std::memset(b->contents(), 0x38, 64);
                {
                    std::lock_guard<std::mutex> lock(timeline.mutex);
                    CHECK(timeline.jobs.empty());
                    timeline.credits = 0;
                }
                const auto before = timeline.snapshot();
                std::thread display([&] { @autoreleasepool { present(); } });
                timeline.await(before.submissions + 1, before.waits + 1);
                Session::Batch producer(*session);
                const Copy copy{a.get(), 0, b.get(), 0, 64};
                Session::Ticket ticket;
                constexpr uint64_t budget = 1000000000;
                CHECK(!producer.blit(&copy, 1) && !producer.submit(budget, ticket));
                timeline.await(before.submissions + 2, before.waits + 1);
                const auto outstanding = timeline.snapshot();
                CHECK(outstanding.waits == before.waits + 1 && outstanding.frees == before.frees);
                CHECK(outstanding.maps == before.maps + 1 && outstanding.unmaps == before.unmaps);
                CHECK(session->close() == kIOReturnBusy);
                CHECK(*static_cast<uint8_t *>(b->contents()) == 0x38);
                timeline.allow(1);
                display.join();
                const auto firstFence = p.diagnostics().fence;
                CHECK(firstFence && *static_cast<uint8_t *>(b->contents()) == 0x38);
                CHECK(timeline.snapshot().waits == before.waits + 1);
                CHECK(session->close() == kIOReturnBusy);
                timeline.inspect = {};
                timeline.allow(1);
                Completion done;
                CHECK(!session->retire(ticket, done) && done.retired && done.fence == firstFence + 1);
                CHECK(*static_cast<uint8_t *>(b->contents()) == 0xe7);
                CHECK(timeline.snapshot().waits == before.waits + 2);
                std::puts("PASS real scanout WaitFence allows independent submit, separate retirement required");
            }
            hot = timeline.snapshot();
            checkHot();
        }
        const auto drained = timeline.snapshot();
        CHECK(drained.frees >= hot.frees + 4 && drained.unmaps >= hot.unmaps + 4);
        CHECK(drained.maps == drained.unmaps);
    }
    CHECK(report->signal.wait());
    const auto &e = report->events;
    CHECK(e.closes == 1 && e.queueCloses == 1 && !e.abandoned);
    CHECK(e.allocations == e.frees && e.maps == e.unmaps && report->imports == report->freed);
    std::printf("PASS scanout pool retirement, discard, pressure and close "
                "(BO %u/%u, CPU maps %u/%u, imports %llu/%llu, abandoned %u)\n",
                e.allocations, e.frees, e.maps, e.unmaps, report->imports, report->freed, e.abandoned);
}

void runXMetalHostTests()
{
    testSerialScanout();
    testScanoutPool();
    PM4Capture capture;
    auto channel = std::make_unique<ImportChannel>();
    auto *trace = channel.get();
    trace->inner.inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
        capture.inspect(h, ib.iova, ib.bytes / 4);
    };

    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel), session));
    id<MTLDevice> device = (id<MTLDevice>)[[xMetalDevice alloc] initWithSession:session];
    CHECK(device != nil);

    verifyEmbeddedLibrary(device);

    using namespace xmetal::scanout;
    // 1. Full PLK110 panel geometry: 1272 x 2772, panel stride 5088 (0x13e0).
    constexpr uint32_t kPanelW = 1272;
    constexpr uint32_t kPanelH = 2772;
    constexpr size_t kPanelStride = kPanelW * 4;       // 5088
    constexpr size_t kPanelBytes = kPanelStride * kPanelH; // 14,103,936
    constexpr size_t kBgraAlignedStride = 5120;        // 64B-aligned IOSurface pitch
    constexpr size_t kRgba16fStride = kPanelW * 8;     // 10176 (64B-aligned)

    MappedPages scanoutPages(kPanelBytes);
    const xmetal::scanout::ScanoutSurface surface{
        scanoutPages.base, scanoutPages.bytes, kPanelStride, kPanelW, kPanelH};

    for (size_t vmPage : {4096u, 16384u}) {
        ImportSpan span{};
        auto plan = [&](size_t stride, size_t authorized, size_t mapped) {
            return planImport(span, scanoutPages.base, kPanelW, kPanelH, stride, 4, authorized, mapped, vmPage);
        };
        CHECK(plan(5120, 14192640, 14192640));
        CHECK(span.visible == 14192608 && span.logical == 14192640 && span.imported == 14192640);
        CHECK(plan(5120, 14192640, 14204928) && span.imported == 14192640);
        CHECK(!plan(5120, 14192639, 14204928));
        CHECK(!plan(5120, 14192640, 14192639));
        CHECK(!plan(5088, 14103936, 14106624));
        CHECK(!plan(5088, 14106624, 14103936));
        CHECK(!plan(5088, 14106623, 14106624));
        CHECK(plan(5088, 14106624, 14106624));
        CHECK(span.visible == 14103936 && span.logical == 14103936 && span.imported == 14106624);
        CHECK(!plan(SIZE_MAX & ~size_t(3), 4096, 4096));
        CHECK(!plan(5088, SIZE_MAX, 14106624));
        CHECK(!planImport(span, scanoutPages.base, kPanelW, 0, 5088, 4, 14106624, 14106624, vmPage));
    }
    {
        Presenter shortDescriptor(device, {scanoutPages.base, kPanelBytes, kPanelStride, kPanelW, kPanelH,
                                           scanoutPages.bytes, 1});
        Presenter shortMap(device, {scanoutPages.base, scanoutPages.bytes, kPanelStride, kPanelW, kPanelH,
                                    kPanelBytes, 1});
        CHECK(!shortDescriptor.ready() && !shortMap.ready() && trace->importCount == 0);
        CHECK(!strcmp(shortMap.diagnostics().stage, "target-range") &&
              shortMap.diagnostics().target.imported == 14106624);
        trace->denyMap = kIOReturnUnsupported;
        Presenter refused(device, surface);
        CHECK(!refused.ready() && trace->imports.empty() && !trace->inner.snapshot().submissions);
        CHECK(refused.diagnostics().status == kIOReturnUnsupported &&
              !strcmp(refused.diagnostics().stage, "bo-map"));
        trace->denyMap = 0;
    }
    xmetal::scanout::Presenter presenter(device, surface);
    CHECK(trace->targetBytes == 14106624 && presenter.diagnostics().target.logical == 14103936);
    CHECK(presenter.ready());
    CHECK(presenter.hasOpaqueCompute());
    CHECK(presenter.hasConvertRender());
    CHECK(presenter.hasOpaqueRender());

    // An unrelated queue may retire between begin/end. Its fence cannot
    // satisfy the watched command, even on this very same session.
    @autoreleasepool {
        int token = 0;
        CHECK(!session->beginScanout(&token));
        CHECK(session->beginScanout(&token) == kIOReturnBusy);
        id<MTLBuffer> a = [device newBufferWithLength:64 options:0];
        id<MTLBuffer> b = [device newBufferWithLength:64 options:0];
        auto cb = [[device newCommandQueue] commandBuffer];
        auto blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:64];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.status == MTLCommandBufferStatusCompleted && [(xMetalCommandBuffer *)cb submittedFence]);
        const auto unmatched = session->endScanout(&token);
        CHECK(!unmatched.fence && !unmatched.retired && !unmatched.failure);
        CHECK(!unmatched.enteredNs && !unmatched.lockedNs && !unmatched.submitNs &&
              !unmatched.acceptedNs && !unmatched.waitNs && !unmatched.returnedNs && !unmatched.reacquiredNs && !unmatched.retiredNs);
        for (auto mark : unmatched.cleanupNs) CHECK(!mark);
    }

    // 1a. Equal-stride BGRA8 -> direct 1D compute (scanout_opaque_vec4), zero render, zero blit.
    MappedPages bgraEqual(kPanelBytes);
    capture.reset();
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, kPanelStride, kPanelW, kPanelH,
                             1, NGP_BGRX8888}) == xmetal::scanout::PresentResult::Ok);
    CHECK(capture.computeDispatches == 2); // 13773 main groups + 1 overlapping tail group
    CHECK(capture.computeGroupsX.size() == 2 && capture.computeGroupsX[0] == 13773 && capture.computeGroupsX[1] == 1);
    CHECK(capture.drawCalls == 0 && capture.memcpyPackets == 0);
    const uint64_t importsAfterFirst = trace->importCount;
    // Repeating mapping=1 reuses the LRU-cached BO with zero extra imports.
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, kPanelStride, kPanelW, kPanelH,
                             1, NGP_BGRX8888}) == xmetal::scanout::PresentResult::Ok);
    CHECK(trace->importCount == importsAfterFirst);

    // 1b. Mismatched-stride BGRA8 (5120 -> 5088) -> single-dispatch 16B-coalesced compute scanout.
    MappedPages bgraWide(kBgraAlignedStride * kPanelH);
    capture.reset();
    CHECK(presenter.present({bgraWide.base, 14192640, kBgraAlignedStride, kPanelW, kPanelH,
                             2, NGP_BGRX8888}) == PresentResult::Ok);
    CHECK(presenter.diagnostics().fence && trace->sourceBytes == 14192640);
    CHECK(!strcmp(presenter.diagnostics().path, "opaque_strided_cs"));
    CHECK(!strcmp(presenter.diagnostics().source.granted, "coherent-ro") &&
          !strcmp(presenter.diagnostics().target.granted, "uncached-rw"));
    CHECK(capture.computeDispatches == 1 && capture.computeGroupsX.size() == 1 &&
          capture.computeGroupsX[0] == 13774);
    CHECK(capture.grids.size() == 1 &&
          capture.grids[0].src == trace->gpuFor(bgraWide.base) &&
          capture.grids[0].dst == trace->gpuFor(scanoutPages.base) &&
          capture.grids[0].readWords == 3548152 && capture.grids[0].writeWords == 3525984);
    CHECK(capture.drawCalls == 0 && capture.memcpyPackets == 0);

    // 1b-u32. Odd 4B-aligned mismatched-stride BGRA8 (19x5, 92 -> 80) -> single-dispatch u32 strided compute.
    {
        MappedPages oddSrc(4096), oddDst(4096);
        Presenter oddP(device, {oddDst.base, oddDst.bytes, 80, 19, 5});
        CHECK(oddP.ready());
        capture.reset();
        CHECK(oddP.present({oddSrc.base, oddSrc.bytes, 92, 19, 5, 0, NGP_BGRX8888}) == PresentResult::Ok);
        CHECK(!strcmp(oddP.diagnostics().path, "opaque_strided_cs"));
        CHECK(capture.computeDispatches == 1 && capture.computeGroupsX.size() == 1 &&
              capture.computeGroupsX[0] == 2);
        CHECK(capture.grids.size() == 1 &&
              capture.grids[0].readWords == 111 && capture.grids[0].writeWords == 99);
        CHECK(capture.drawCalls == 0 && capture.memcpyPackets == 0);
    }

    // 1c. RGBA16F linear (1272 x 2772, stride 10176 -> 5088) -> scanout_convert_fs + exact 65536 linear LUT + blit.
    MappedPages halfFrame(kRgba16fStride * kPanelH);
    capture.reset();
    capture.lookupTableEncoded = false;
    CHECK(presenter.present({halfFrame.base, halfFrame.bytes, kRgba16fStride, kPanelW, kPanelH,
                             3, NGP_RGBA16F_LINEAR}) == xmetal::scanout::PresentResult::Ok);
    CHECK(capture.computeDispatches == 0);
    CHECK(capture.drawCalls == 1 && capture.lastDrawSlots == 2);
    CHECK(capture.sawLookupTable && capture.lookupTableVerified);
    CHECK(capture.memcpyPackets >= kPanelH && capture.memcpyBytes == kPanelBytes);

    // 1d. Encoded tight rows narrow directly, including the panel's final 32 pixels.
    const uint64_t importsBeforeEncoded = trace->importCount;
    capture.reset();
    capture.lookupTableEncoded = true;
    CHECK(presenter.present({halfFrame.base, halfFrame.bytes, kRgba16fStride, kPanelW, kPanelH,
                             3, NGP_RGBA16F_ENCODED}) == xmetal::scanout::PresentResult::Ok);
    CHECK(trace->importCount == importsBeforeEncoded); // Same mapping=3 reused!
    CHECK(!strcmp(presenter.diagnostics().path, "encoded_cs"));
    capture.checkPacked(trace->gpuFor(halfFrame.base),trace->gpuFor(scanoutPages.base),kPanelW*kPanelH);

    // 1e. 4-slot LRU eviction: fill slots 4 and 5 (evicts oldest mapping=1), then re-present mapping=1.
    MappedPages extra1(kPanelBytes);
    MappedPages extra2(kPanelBytes);
    CHECK(presenter.present({extra1.base, extra1.bytes, kPanelStride, kPanelW, kPanelH,
                             4, NGP_BGRX8888}) == xmetal::scanout::PresentResult::Ok);
    CHECK(presenter.present({extra2.base, extra2.bytes, kPanelStride, kPanelW, kPanelH,
                             5, NGP_BGRX8888}) == xmetal::scanout::PresentResult::Ok);
    const uint64_t importsBeforeReimport = trace->importCount;
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, kPanelStride, kPanelW, kPanelH,
                             1, NGP_BGRX8888}) == xmetal::scanout::PresentResult::Ok);
    CHECK(trace->importCount == importsBeforeReimport + 1);

    // 1f. Invalid offers rejected cleanly.
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, kPanelStride, kPanelW, kPanelH,
                             1, 99u}) == xmetal::scanout::PresentResult::BadFrame);
    CHECK(presenter.present({static_cast<const uint8_t *>(bgraEqual.base) + 4, bgraEqual.bytes,
                             kPanelStride, kPanelW, kPanelH, 0, NGP_BGRX8888}) ==
          xmetal::scanout::PresentResult::BadFrame);
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, kPanelStride - 4, kPanelW, kPanelH,
                             0, NGP_BGRX8888}) == xmetal::scanout::PresentResult::BadFrame);

    const auto before = trace->importCount;
    CHECK(presenter.present({bgraWide.base, 14192639, 5120, kPanelW, kPanelH, 100, NGP_BGRX8888}) ==
          PresentResult::BadFrame);
    CHECK(!strcmp(presenter.diagnostics().stage, "source-range"));
    CHECK(presenter.present({surface.base, surface.bytes, 5088, kPanelW, kPanelH, 101, NGP_BGRX8888}) ==
          PresentResult::BadFrame);
    CHECK(!strcmp(presenter.diagnostics().stage, "alias") && trace->importCount == before);
    // A new mapping id can reuse the identical VA. Never reuse its old BO.
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, 5088, kPanelW, kPanelH, 11, NGP_BGRX8888}) ==
          PresentResult::Ok);
    CHECK(trace->importCount == before + 1);
    trace->denyImport = kIOReturnNotPermitted;
    CHECK(presenter.present({bgraEqual.base, bgraEqual.bytes, 5088, kPanelW, kPanelH, 12, NGP_BGRX8888}) ==
          PresentResult::NoResource);
    CHECK(!strcmp(presenter.diagnostics().stage, "bo-import") &&
          presenter.diagnostics().status == kIOReturnNotPermitted && !presenter.diagnostics().fence);
    trace->denyImport = 0;
    std::puts("PASS GOP 4K/16K range, 14192640 exact, 14103936+2688 grant, no staged imports, VA replacement");

    // 2. Scalar scanout_opaque path (totalBytes = 340: >= 256, < 1024, 4B aligned, not 16B aligned).
    MappedPages smallDst(4096);
    MappedPages smallSrc(4096);
    xmetal::scanout::Presenter smallPresenter(device, {smallDst.base, smallDst.bytes, 68, 17, 5});
    CHECK(smallPresenter.ready());
    capture.reset();
    CHECK(smallPresenter.present({smallSrc.base, smallSrc.bytes, 68, 17, 5, 0, NGP_BGRX8888}) ==
          xmetal::scanout::PresentResult::Ok);
    CHECK(capture.computeDispatches == 2); // 1 main group (256B) + 1 overlapping tail group (256B)
    CHECK(capture.computeGroupsX[0] == 1 && capture.computeGroupsX[1] == 1);
    MappedPages otherDst(4096), otherSrc(4096);
    for (uint64_t gen : {1u, 2u}) {
        @autoreleasepool {
            Presenter connected(device, {otherDst.base, 4096, 68, 17, 5, 4096, gen});
            CHECK(connected.ready());
            FrameOffer frame{otherSrc.base, 4096, 68, 17, 5, 1, NGP_BGRX8888, gen, 1};
            CHECK(connected.present(frame) == PresentResult::Ok);
            const auto receipt = connected.diagnostics();
            CHECK(receipt.fence && receipt.generation == gen && receipt.sequence == 1 && !receipt.status);
            const auto calls = trace->inner.snapshot().submissions;
            CHECK(connected.present(frame) == PresentResult::StaleOffer);
            ++frame.sequence;
            --frame.generation;
            CHECK(connected.present(frame) == PresentResult::StaleOffer);
            CHECK(trace->inner.snapshot().submissions == calls);
            frame.generation = gen;
            CHECK(!mprotect(otherSrc.base, otherSrc.bytes, PROT_NONE));
            CHECK(connected.present(frame) == PresentResult::GpuFailed);
            CHECK(!strcmp(connected.diagnostics().stage, "bind-resources") &&
                  connected.diagnostics().status == kIOReturnNotReady &&
                  trace->inner.snapshot().submissions == calls);
            CHECK(!mprotect(otherSrc.base, otherSrc.bytes, PROT_READ | PROT_WRITE));
            ++frame.sequence;
            trace->inner.rejectSubmission(kIOReturnUnsupported);
            CHECK(connected.present(frame) == PresentResult::GpuFailed);
            auto diag = connected.diagnostics();
            CHECK(!strcmp(diag.stage, "submit") && diag.status == kIOReturnUnsupported &&
                  !diag.quarantined && !diag.fence);
        }
    }
    std::puts("PASS GOP connection generation, stale sequence, submit failure and retired fence");

    // The narrowing kernel cannot be submitted with ordinary buffers,
    // incomplete ranges, swapped roles or outside the GOP receipt scope.
    {
        MappedPages srcPages(4096),dstPages(4096);
        @autoreleasepool {
            size_t count=0;
            auto *raw=static_cast<const uint8_t *>(embeddedMetallib(&count));
            std::string error;
            auto library=xmetal::air::Library::open(raw,count,error);
            CHECK(library);
            auto shader=library->compileDirectBuffers(XMETAL_A840_CHIP_ID,"scanout_encoded",{},error);
            CHECK(shader && sm8850gpu::compute::packsWords(*shader));
            ImportSpan in{},out{};
            CHECK(planImport(in,srcPages.base,129,1,129*8,8,4096,4096,4096));
            CHECK(planImport(out,dstPages.base,129,1,129*4,4,4096,4096,4096));
            id<MTLBuffer> src=nil,dst=nil;
            bool borrowed=false;
            const char *stage=nullptr;
            CHECK(!importGOP(device,srcPages.base,in,false,src,borrowed,stage) && !borrowed);
            CHECK(!importGOP(device,dstPages.base,out,true,dst,borrowed,stage) && !borrowed);
            auto *a=[(xMetalBuffer *)src backing], *b=[(xMetalBuffer *)dst backing];
            auto *ordinary=[(xMetalDevice *)device newBufferWithLength:2048 options:0];
            CHECK(a && b && ordinary && a->length()==129*8 && b->length()==129*4);
            CHECK(encodedScanoutBuffers(*a,*b,129,1) && !encodedScanoutBuffers(*a,*b,128,1));
            CHECK(!encodedScanoutBuffers(*b,*a) && !encodedScanoutBuffers(*a,*a));
            CHECK(!encodedScanoutBuffers(*ordinary.backing,*b) && !encodedScanoutBuffers(*a,*ordinary.backing));
            auto append = [&](const Buffer *input, uint64_t from, const Buffer *output, uint64_t to, uint32_t groups) {
                Session::Batch batch(*session,Session::Programs::OneShot);
                return NativeCompute::append(batch,*shader,*input,from,*output,to,groups);
            };
            const auto submissions=trace->inner.snapshot().submissions;
            CHECK(!append(a,0,b,0,2) && !append(a,65*8,b,65*4,1));
            CHECK(append(a,0,b,0,1) && append(a,0,b,0,3) && append(a,0,b,0,UINT32_MAX));
            CHECK(append(a,64*8,b,65*4,1) && append(a,65*8,b,64*4,1));
            CHECK(append(a,64*8,b,64*4,1) && append(a,66*8,b,66*4,1));
            CHECK(append(a,4,b,0,1) && append(a,0,b,2,1) && append(a,0,a,0,1));
            CHECK(append(ordinary.backing,0,b,0,2)==kIOReturnNotPermitted);
            CHECK(append(a,0,ordinary.backing,0,2)==kIOReturnNotPermitted);
            Session::Batch outside(*session, Session::Programs::OneShot);
            Completion done{};
            CHECK(!NativeCompute::append(outside,*shader,*a,0,*b,0,2));
            CHECK(outside.execute(1000000,done)==kIOReturnNotPermitted && !done.fence && !done.retired);
            CHECK(trace->inner.snapshot().submissions==submissions);
        }
    }

    // Exact full groups, deliberately small tails, rejected alias/length
    // and the encoded LUT fallback for non-tight source or destination.
    for (const uint32_t pixels : {64u,65u,95u,96u,97u,127u,128u}) {
        MappedPages dst(4096),src(4096);
        Presenter p(device,{dst.base,dst.bytes,pixels*4,pixels,1});
        capture.reset();
        CHECK(p.present({src.base,src.bytes,pixels*8,pixels,1,41,NGP_RGBA16F_ENCODED}) == PresentResult::Ok);
        CHECK(!strcmp(p.diagnostics().path,"encoded_cs"));
        capture.checkPacked(trace->gpuFor(src.base),trace->gpuFor(dst.base),pixels);
        const auto submitted = trace->inner.snapshot().submissions;
        CHECK(p.present({dst.base,dst.bytes,pixels*8,pixels,1,0,NGP_RGBA16F_ENCODED}) == PresentResult::BadFrame);
        CHECK(p.present({src.base,4095,pixels*8,pixels,1,0,NGP_RGBA16F_ENCODED}) == PresentResult::BadFrame);
        CHECK(trace->inner.snapshot().submissions == submitted);
    }
    for (unsigned layout : {0u,1u,2u}) {
        constexpr uint32_t w=16;
        const uint32_t h = layout ? 4 : 3;
        const size_t in = layout==1 ? 256 : 128, out = layout==2 ? 128 : 64;
        MappedPages dst(4096),src(4096);
        Presenter p(device,{dst.base,dst.bytes,out,w,h});
        capture.reset();
        capture.lookupTableEncoded = true;
        CHECK(p.present({src.base,src.bytes,in,w,h,0,NGP_RGBA16F_ENCODED}) == PresentResult::Ok);
        CHECK(!strcmp(p.diagnostics().path,"convert_fs") && !capture.computeDispatches &&
              capture.drawCalls==1 && capture.lookupTableVerified && capture.memcpyBytes==w*h*4);
    }
    std::puts("PASS encoded RGhA tight 8:4 descriptors, exact tails, alias guards and padded LUT fallback");

    // 3. Real-device backboardd same-VA IOSurface alias zero-copy reuse (boot107 regression):
    //    backboardd binds 1272x2772 RGhA (pitch=10176, alloc=28209152, cache=0x700, usage=5, fbOnly=1)
    //    and 1272x2772 BGRA (pitch=5120, alloc=14192640, cache=0x700, usage=5, fbOnly=1) on the
    //    same xMetalDevice, then WAIT_SWAP offers IOSurfaceGetBaseAddress(surface) to Presenter.
    {
        auto *xdev = (xMetalDevice *)device;
        id<MTLCommandQueue> renderQueue = [device newCommandQueue];
        CHECK(renderQueue != nil);

        auto renderClear = [&](xMetalTexture *tex) {
            auto *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
            id<MTLCommandBuffer> cb = [renderQueue commandBuffer];
            auto *re = [(xMetalCommandBuffer *)cb renderCommandEncoderWithDescriptor:rpd colorTexture:tex];
            CHECK(re != nil);
            [re endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error);
        };

        // 3a. 1272x2772 RGhA (pitch=10176, alloc=28209152, surfaceCache=0x700, usage=5, fbOnly=1).
        IOSurfaceRef rghaSurf = makeImage(kPanelW, kPanelH, kRgba16fStride, 28209152, 0,
                                          0x52476841, false, false, 8, kIOMapRealTimeCache);
        CHECK(rghaSurf && IOSurfaceGetAllocSize(rghaSurf) == 28209152 &&
              IOSurfaceGetBytesPerRow(rghaSurf) == kRgba16fStride &&
              IOSurfaceGetCacheMode(rghaSurf) == kIOMapRealTimeCache);
        @autoreleasepool {
            MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<ScanoutDisplayFramebuffer>)d setFramebufferOnly:YES];
            xMetalTexture *tex = [xdev newTextureWithDescriptor:d iosurface:rghaSurf plane:0];
            CHECK(tex && tex.isFramebufferOnly && tex.backing && tex.backing->length() == 28209152 &&
                  IOSurfaceGetUseCount(rghaSurf) == 1);

            const uint64_t importsBefore = trace->importCount;
            const uint64_t mapsBefore = trace->mapCount;
            const uint64_t freesBefore = trace->freeCount;
            const uint64_t gpuAddr = tex.backing->gpuAddress();

            for (bool encoded : {true, false}) {
                capture.reset();
                capture.lookupTableEncoded = encoded;
                const auto res = presenter.present({
                    IOSurfaceGetBaseAddress(rghaSurf), 28209152, kRgba16fStride, kPanelW, kPanelH,
                    21, encoded ? NGP_RGBA16F_ENCODED : NGP_RGBA16F_LINEAR});
                const auto diag = presenter.diagnostics();
                if (res != PresentResult::Ok) {
                    std::fprintf(stderr, "RGhA IOSurface alias failed: res=%d stage=%s status=0x%x\n",
                                 int(res), diag.stage ? diag.stage : "-", unsigned(diag.status));
                }
                CHECK(res == PresentResult::Ok);
                CHECK(diag.fence && !diag.status && !diag.quarantined);
                CHECK(!strcmp(diag.source.granted, "alias-uncached"));
                CHECK(trace->importCount == importsBefore && trace->mapCount == mapsBefore &&
                      trace->freeCount == freesBefore);
                if (encoded) {
                    CHECK(!strcmp(diag.path,"encoded_cs"));
                    capture.checkPacked(gpuAddr,trace->gpuFor(scanoutPages.base),kPanelW*kPanelH);
                    CHECK(tex.backing->length() == 28209152);
                    continue;
                }
                CHECK(!strcmp(diag.path,"convert_fs"));
                CHECK(capture.computeDispatches == 0 && capture.drawCalls == 1 && capture.lastDrawSlots == 2);
                CHECK(capture.sawLookupTable && capture.lookupTableVerified);
                CHECK(capture.memcpyPackets >= kPanelH && capture.memcpyBytes == kPanelBytes);
                std::array<uint32_t, 16> expectedDesc{};
                const xmetal::a8xx::ImageSpec spec{xmetal::a8xx::Format::RGBA16Float,
                    xmetal::a8xx::Placement::Linear, kPanelW, kPanelH, xmetal::a8xx::Sampled, 1,
                    uint32_t(kRgba16fStride), 0};
                CHECK(xmetal::a8xx::bindLinearSample(spec, gpuAddr, 28209152, expectedDesc));
                CHECK(capture.lastSampledDesc == expectedDesc);
                CHECK(tex.backing->length() == 28209152);
            }
            // Original IOSurface texture remains renderable after scanout.
            renderClear(tex);
        }
        // Dropping backboardd's texture must immediately drop IOSurface use count to 0
        // (Presenter must not retain borrowed IOSurfaces past present()) and allow rebinding.
        CHECK(IOSurfaceGetUseCount(rghaSurf) == 0);
        @autoreleasepool {
            MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<ScanoutDisplayFramebuffer>)d setFramebufferOnly:YES];
            xMetalTexture *rebound = [xdev newTextureWithDescriptor:d iosurface:rghaSurf plane:0];
            CHECK(rebound && IOSurfaceGetUseCount(rghaSurf) == 1);
            renderClear(rebound);
        }
        CHECK(IOSurfaceGetUseCount(rghaSurf) == 0);
        CFRelease(rghaSurf);

        // 3b. 1272x2772 BGRA (pitch=5120, alloc=14192640, surfaceCache=0x700, usage=5, fbOnly=1).
        IOSurfaceRef bgraSurf = makeImage(kPanelW, kPanelH, kBgraAlignedStride, 14192640, 0,
                                          0x42475241, false, false, 4, kIOMapRealTimeCache);
        CHECK(bgraSurf && IOSurfaceGetAllocSize(bgraSurf) == 14192640 &&
              IOSurfaceGetBytesPerRow(bgraSurf) == kBgraAlignedStride &&
              IOSurfaceGetCacheMode(bgraSurf) == kIOMapRealTimeCache);
        @autoreleasepool {
            MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
            d.pixelFormat = MTLPixelFormatBGRA8Unorm;
            d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<ScanoutDisplayFramebuffer>)d setFramebufferOnly:YES];
            xMetalTexture *tex = [xdev newTextureWithDescriptor:d iosurface:bgraSurf plane:0];
            CHECK(tex && tex.isFramebufferOnly && tex.backing && tex.backing->length() == 14192640);

            const uint64_t importsBefore = trace->importCount;
            const uint64_t mapsBefore = trace->mapCount;
            const uint64_t gpuAddr = tex.backing->gpuAddress();
            capture.reset();
            CHECK(presenter.present({
                IOSurfaceGetBaseAddress(bgraSurf), 14192640, kBgraAlignedStride, kPanelW, kPanelH,
                22, NGP_BGRX8888}) == PresentResult::Ok);
            const auto diag = presenter.diagnostics();
            CHECK(diag.fence && !diag.status && !diag.quarantined &&
                  !strcmp(diag.source.granted, "alias-uncached") &&
                  !strcmp(diag.path, "opaque_strided_cs"));
            CHECK(trace->importCount == importsBefore && trace->mapCount == mapsBefore);
            CHECK(capture.computeDispatches == 1 && capture.computeGroupsX.size() == 1 &&
                  capture.computeGroupsX[0] == 13774);
            CHECK(capture.grids.size() == 1 && capture.grids[0].src == gpuAddr &&
                  capture.grids[0].dst == trace->gpuFor(scanoutPages.base) &&
                  capture.grids[0].readWords == 3548152 && capture.grids[0].writeWords == 3525984);
            CHECK(capture.drawCalls == 0 && capture.memcpyPackets == 0);
            CHECK(tex.backing->length() == 14192640);
            renderClear(tex);
        }
        CHECK(IOSurfaceGetUseCount(bgraSurf) == 0);

        // 3c. RenderTarget-only (usage=4, drawable=1, fbOnly=1) IOSurface:
        //     public ShaderRead alias must still be rejected, while driver-private scanout succeeds zero-copy.
        @autoreleasepool {
            MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
            d.pixelFormat = MTLPixelFormatBGRA8Unorm;
            d.usage = MTLTextureUsageRenderTarget;
            [(id<ScanoutDisplayFramebuffer>)d setIsDrawable:YES];
            [(id<ScanoutDisplayFramebuffer>)d setFramebufferOnly:YES];
            xMetalTexture *rtOnly = [xdev newTextureWithDescriptor:d iosurface:bgraSurf plane:0];
            CHECK(rtOnly && rtOnly.isFramebufferOnly && rtOnly.usage == MTLTextureUsageRenderTarget);

            MTLTextureDescriptor *pubRead = targetDescriptor(kPanelW, kPanelH);
            pubRead.pixelFormat = MTLPixelFormatBGRA8Unorm;
            pubRead.usage = MTLTextureUsageShaderRead;
            CHECK(![xdev newTextureWithDescriptor:pubRead iosurface:bgraSurf plane:0]);

            const uint64_t importsBefore = trace->importCount;
            const uint64_t mapsBefore = trace->mapCount;
            capture.reset();
            CHECK(presenter.present({
                IOSurfaceGetBaseAddress(bgraSurf), 14192640, kBgraAlignedStride, kPanelW, kPanelH,
                23, NGP_BGRX8888}) == PresentResult::Ok);
            CHECK(trace->importCount == importsBefore && trace->mapCount == mapsBefore);
            CHECK(!strcmp(presenter.diagnostics().source.granted, "alias-uncached"));
            CHECK(!strcmp(presenter.diagnostics().path, "opaque_strided_cs"));
            CHECK(capture.computeDispatches == 1 && capture.drawCalls == 0 && capture.memcpyPackets == 0);

            // Target (Claim::GOP::Target) must NEVER borrow an IOSurface.
            Presenter badTarget(device, {IOSurfaceGetBaseAddress(bgraSurf), 14192640,
                                         kBgraAlignedStride, kPanelW, kPanelH});
            CHECK(!badTarget.ready() && !badTarget.diagnostics().quarantined &&
                  !strcmp(badTarget.diagnostics().stage, "import-claim") &&
                  badTarget.diagnostics().status == kIOReturnBadArgument);
        }
        CHECK(IOSurfaceGetUseCount(bgraSurf) == 0);
        CFRelease(bgraSurf);

        // 3d. 3-surface RGhA swapchain rotation (9 frames): 0 extra BoImport / BoMap / BoFree.
        IOSurfaceRef chain[3]{};
        @autoreleasepool {
            NSMutableArray<xMetalTexture *> *textures = [NSMutableArray arrayWithCapacity:3];
            MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
            d.pixelFormat = MTLPixelFormatRGBA16Float;
            d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            [(id<ScanoutDisplayFramebuffer>)d setFramebufferOnly:YES];
            for (unsigned i = 0; i < 3; ++i) {
                chain[i] = makeImage(kPanelW, kPanelH, kRgba16fStride, 28209152, 0,
                                     0x52476841, false, false, 8, kIOMapRealTimeCache);
                CHECK(chain[i]);
                xMetalTexture *t = [xdev newTextureWithDescriptor:d iosurface:chain[i] plane:0];
                CHECK(t);
                [textures addObject:t];
            }
            const uint64_t importsBefore = trace->importCount;
            const uint64_t mapsBefore = trace->mapCount;
            const uint64_t freesBefore = trace->freeCount;
            capture.lookupTableEncoded = true;
            for (unsigned frame = 0; frame < 9; ++frame) {
                IOSurfaceRef s = chain[frame % 3];
                capture.reset();
                CHECK(presenter.present({IOSurfaceGetBaseAddress(s), 28209152, kRgba16fStride,
                                         kPanelW, kPanelH, 30u + (frame % 3), NGP_RGBA16F_ENCODED}) ==
                      PresentResult::Ok);
                CHECK(!strcmp(presenter.diagnostics().source.granted, "alias-uncached"));
                CHECK(!strcmp(presenter.diagnostics().path,"encoded_cs"));
                capture.checkPacked(trace->gpuFor(IOSurfaceGetBaseAddress(s)),
                                    trace->gpuFor(scanoutPages.base),kPanelW*kPanelH);
            }
            CHECK(trace->importCount == importsBefore && trace->mapCount == mapsBefore &&
                  trace->freeCount == freesBefore);
        }
        for (unsigned i = 0; i < 3; ++i) {
            CHECK(IOSurfaceGetUseCount(chain[i]) == 0);
            CFRelease(chain[i]);
        }

        // 3e. Equal-stride BGRA IOSurface -> direct compute (scanout_opaque_vec4) zero-copy path.
        {
            constexpr uint32_t eqW = 256, eqH = 4;
            constexpr size_t eqStride = eqW * 4; // 1024, 64B-aligned
            constexpr size_t eqBytes = eqStride * eqH; // 4096
            MappedPages eqDst(eqBytes);
            Presenter eqPresenter(device, {eqDst.base, eqDst.bytes, eqStride, eqW, eqH});
            CHECK(eqPresenter.ready());
            IOSurfaceRef eqSurf = makeImage(eqW, eqH, eqStride, eqBytes, 0,
                                            0x42475241, false, false, 4, kIOMapRealTimeCache);
            CHECK(eqSurf);
            @autoreleasepool {
                MTLTextureDescriptor *d = targetDescriptor(eqW, eqH);
                d.pixelFormat = MTLPixelFormatBGRA8Unorm;
                d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                xMetalTexture *eqTex = [xdev newTextureWithDescriptor:d iosurface:eqSurf plane:0];
                CHECK(eqTex && eqTex.backing->length() == eqBytes);
                const uint64_t importsBefore = trace->importCount;
                capture.reset();
                CHECK(eqPresenter.present({IOSurfaceGetBaseAddress(eqSurf), eqBytes, eqStride, eqW, eqH,
                                           40, NGP_BGRX8888}) == PresentResult::Ok);
                CHECK(trace->importCount == importsBefore);
                CHECK(!strcmp(eqPresenter.diagnostics().source.granted, "alias-uncached"));
                CHECK(capture.computeDispatches == 1 && capture.computeGroupsX.size() == 1 &&
                      capture.computeGroupsX[0] == 4 && capture.drawCalls == 0 && capture.memcpyPackets == 0);
            }
            CHECK(IOSurfaceGetUseCount(eqSurf) == 0);
            CFRelease(eqSurf);
        }

        // 3f. Staged IOSurface (cache=0 without ImportRwCoherent) must be cleanly rejected
        //     without quarantine, and a different-device IOSurface must never be borrowed.
        {
            IOSurfaceRef stagedSurf = makeImage(kPanelW, kPanelH, kBgraAlignedStride, 14192640, 0,
                                                0x42475241, false, false, 4, kIOSurfaceMapDefaultCache);
            CHECK(stagedSurf);
            @autoreleasepool {
                MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
                d.pixelFormat = MTLPixelFormatBGRA8Unorm;
                d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                xMetalTexture *stagedTex = [xdev newTextureWithDescriptor:d iosurface:stagedSurf plane:0];
                CHECK(stagedTex != nil);
                const uint64_t importsBefore = trace->importCount;
                CHECK(presenter.present({IOSurfaceGetBaseAddress(stagedSurf), 14192640, kBgraAlignedStride,
                                         kPanelW, kPanelH, 50, NGP_BGRX8888}) == PresentResult::NoResource);
                const auto diag = presenter.diagnostics();
                CHECK(!strcmp(diag.stage, "import-claim") && diag.status == kIOReturnUnsupported &&
                      !diag.quarantined && presenter.ready() && trace->importCount == importsBefore);
            }
            CHECK(IOSurfaceGetUseCount(stagedSurf) == 0);
            CFRelease(stagedSurf);

            auto otherCh = std::make_unique<ImportChannel>();
            std::shared_ptr<Session> otherSession;
            CHECK(!Session::open(std::move(otherCh), otherSession));
            xMetalDevice *otherDev = [[xMetalDevice alloc] initWithSession:otherSession];
            CHECK(otherDev != nil);
            IOSurfaceRef foreignSurf = makeImage(kPanelW, kPanelH, kBgraAlignedStride, 14192640, 0,
                                                 0x42475241, false, false, 4, kIOMapRealTimeCache);
            CHECK(foreignSurf);
            @autoreleasepool {
                MTLTextureDescriptor *d = targetDescriptor(kPanelW, kPanelH);
                d.pixelFormat = MTLPixelFormatBGRA8Unorm;
                d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                xMetalTexture *foreignTex = [otherDev newTextureWithDescriptor:d iosurface:foreignSurf plane:0];
                CHECK(foreignTex != nil);
                CHECK(presenter.present({IOSurfaceGetBaseAddress(foreignSurf), 14192640, kBgraAlignedStride,
                                         kPanelW, kPanelH, 51, NGP_BGRX8888}) == PresentResult::NoResource);
                const auto diag = presenter.diagnostics();
                CHECK(!strcmp(diag.stage, "import-claim") && diag.status == kIOReturnBadArgument &&
                      !diag.quarantined && presenter.ready());
            }
            CHECK(IOSurfaceGetUseCount(foreignSurf) == 0);
            CFRelease(foreignSurf);
        }
        std::puts("PASS backboardd same-VA IOSurface zero-copy alias (1272x2772 RGhA/BGRA, RT-only, 3-buf chain, compute, staged/foreign/target guards)");
    }

    // The last test poisons this transport. An accepted but unretired
    // command must hold both mapped BOs and prevent any further presents.
    {
        Presenter connected(device, {otherDst.base, 4096, 68, 17, 5, 4096, 3});
        CHECK(connected.ready());
        FrameOffer frame{otherSrc.base, 4096, 136, 17, 5, 1, NGP_RGBA16F_ENCODED, 3, 6};
        CHECK(connected.present(frame) == PresentResult::Ok);
        const auto warm = trace->inner.snapshot();
        {
            std::lock_guard<std::mutex> guard(trace->inner.mutex);
            trace->inner.fault = TimelineChannel::Timeout;
        }
        ++frame.sequence;
        CHECK(connected.present(frame) == PresentResult::GpuFailed);
        auto d = connected.diagnostics();
        CHECK(d.status == kIOReturnTimeout && !strcmp(d.stage, "wait") && d.sequence == 7 &&
              d.fence && d.quarantined && !connected.ready());
        session->trimScanoutPages();
        const auto failed = trace->inner.snapshot();
        CHECK(warm.allocations == failed.allocations && warm.frees == failed.frees &&
              warm.maps == failed.maps && warm.unmaps == failed.unmaps);
        const auto beforeTimeout = failed.submissions;
        ++frame.sequence;
        CHECK(connected.present(frame) == PresentResult::BadScanout);
        CHECK(connected.diagnostics().sequence == 7 && trace->inner.snapshot().submissions == beforeTimeout);
    }
    unsigned held = 0;
    for (const auto &entry : trace->imports)
        held += entry.second.base == uintptr_t(otherSrc.base) || entry.second.base == uintptr_t(otherDst.base);
    CHECK(held == 2);
    std::puts("PASS GOP bounded reconnect, WaitFence timeout quarantines the connection and both imports");
    std::printf("PASS xMetal host scanout (1272x2772 RGhA/BGRA + A840 PM4 + 65536 LUT + poster policy)\n");
}
#else
void runAppleReferenceTests()
{
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    CHECK(device != nil);
    verifyEmbeddedLibrary(device);

    // A. scanout_opaque_vec4 (257 x 4 = 4112 bytes: 4 main groups + 1 overlapping tail group + guard sentinel).
    {
        constexpr uint32_t W = 257, H = 4;
        constexpr size_t stride = W * 4;
        constexpr size_t totalBytes = stride * H; // 4112
        MappedPages src(totalBytes + 256);
        MappedPages dst(totalBytes + 256);
        auto *sp = static_cast<uint32_t *>(src.base);
        auto *dp = static_cast<uint32_t *>(dst.base);
        for (size_t i = 0; i < W * H; ++i) {
            const uint32_t a = static_cast<uint32_t>((i * 37u) & 0xffu);
            const uint32_t r = static_cast<uint32_t>((i * 13u + 3u) & 0xffu);
            const uint32_t g = static_cast<uint32_t>((i * 29u + 7u) & 0xffu);
            const uint32_t b = static_cast<uint32_t>((i * 53u + 11u) & 0xffu);
            sp[i] = (a << 24) | (r << 16) | (g << 8) | b;
        }
        for (size_t i = W * H; i < (totalBytes + 256) / 4; ++i) dp[i] = 0xdeadbeefu;

        xmetal::scanout::Presenter presenter(device, {dst.base, dst.bytes, stride, W, H});
        CHECK(presenter.ready() && presenter.hasOpaqueCompute());
        CHECK(presenter.present({src.base, src.bytes, stride, W, H, 1, NGP_BGRX8888}) ==
              xmetal::scanout::PresentResult::Ok);
        for (size_t i = 0; i < W * H; ++i) CHECK(dp[i] == (sp[i] | 0xff000000u));
        for (size_t i = W * H; i < (totalBytes + 256) / 4; ++i) CHECK(dp[i] == 0xdeadbeefu);
    }

    // B. scanout_opaque scalar (17 x 5 = 340 bytes: 1 main group + 1 overlapping tail group + guard sentinel).
    {
        constexpr uint32_t W = 17, H = 5;
        constexpr size_t stride = W * 4;
        static_assert(stride * H == 340);
        MappedPages src(4096);
        MappedPages dst(4096);
        auto *sp = static_cast<uint32_t *>(src.base);
        auto *dp = static_cast<uint32_t *>(dst.base);
        for (size_t i = 0; i < W * H; ++i) {
            sp[i] = (static_cast<uint32_t>(i & 0x7fu) << 24) | static_cast<uint32_t>(i * 0x010203u & 0xffffffu);
        }
        for (size_t i = W * H; i < 1024; ++i) dp[i] = 0xcafebabeu;

        xmetal::scanout::Presenter presenter(device, {dst.base, dst.bytes, stride, W, H});
        CHECK(presenter.ready() && presenter.hasOpaqueCompute());
        CHECK(presenter.present({src.base, src.bytes, stride, W, H, 0, NGP_BGRX8888}) ==
              xmetal::scanout::PresentResult::Ok);
        for (size_t i = 0; i < W * H; ++i) CHECK(dp[i] == (sp[i] | 0xff000000u));
        for (size_t i = W * H; i < 1024; ++i) CHECK(dp[i] == 0xcafebabeu);
    }

    // C. scanout_opaque_fs mismatched stride (256 x 4, src stride 1088 -> dst stride 1024): exact all 256 channel codes.
    {
        constexpr uint32_t W = 256, H = 4;
        const size_t minAlign = [device minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm];
        const size_t srcStride = ((W * 4 + 64 + minAlign - 1) / minAlign) * minAlign;
        constexpr size_t dstStride = W * 4;
        MappedPages src(srcStride * H);
        MappedPages dst(dstStride * H);
        for (uint32_t y = 0; y < H; ++y) {
            auto *row = reinterpret_cast<uint32_t *>(static_cast<uint8_t *>(src.base) + y * srcStride);
            for (uint32_t x = 0; x < W; ++x) {
                const uint32_t r = x;
                const uint32_t g = (x + y * 64u) & 0xffu;
                const uint32_t b = (255u - x);
                const uint32_t a = (x ^ (y * 0x55u)) & 0xffu;
                row[x] = (a << 24) | (r << 16) | (g << 8) | b;
            }
        }
        xmetal::scanout::Presenter presenter(device, {dst.base, dst.bytes, dstStride, W, H});
        CHECK(presenter.ready() && presenter.hasOpaqueRender());
        CHECK(presenter.present({src.base, src.bytes, srcStride, W, H, 2, NGP_BGRX8888}) ==
              xmetal::scanout::PresentResult::Ok);
        CHECK(!strcmp(presenter.diagnostics().path, "opaque_strided_cs"));
        for (uint32_t y = 0; y < H; ++y) {
            const auto *srow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(src.base) + y * srcStride);
            const auto *drow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(dst.base) + y * dstStride);
            for (uint32_t x = 0; x < W; ++x) {
                CHECK(drow[x] == (srow[x] | 0xff000000u));
            }
        }
    }

    // C2. Non-power-of-2 16B-aligned (1272x2772, 5120 -> 5088) vec4 strided compute
    //     and odd 4B-aligned (19x5, 92 -> 80) u32 strided compute with guard sentinels.
    {
        constexpr uint32_t W = 1272, H = 2772;
        constexpr size_t srcStride = 5120, dstStride = 5088;
        MappedPages src(srcStride * H);
        MappedPages dst(dstStride * H + 256);
        std::memset(dst.base, 0x5a, dst.bytes);
        for (uint32_t y = 0; y < H; ++y) {
            auto *row = reinterpret_cast<uint32_t *>(static_cast<uint8_t *>(src.base) + y * srcStride);
            for (uint32_t x = 0; x < W; ++x)
                row[x] = (((x ^ y) & 0x7fu) << 24) | ((y & 0xffu) << 16) | (((x * 3u) & 0xffu) << 8) | ((x + y) & 0xffu);
        }
        xmetal::scanout::Presenter p(device, {dst.base, dst.bytes, dstStride, W, H});
        CHECK(p.ready());
        CHECK(p.present({src.base, src.bytes, srcStride, W, H, 10, NGP_BGRX8888}) ==
              xmetal::scanout::PresentResult::Ok);
        CHECK(!strcmp(p.diagnostics().path, "opaque_strided_cs"));
        for (uint32_t y = 0; y < H; ++y) {
            const auto *srow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(src.base) + y * srcStride);
            const auto *drow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(dst.base) + y * dstStride);
            for (uint32_t x = 0; x < W; ++x) CHECK(drow[x] == (srow[x] | 0xff000000u));
        }
        const auto *tail = static_cast<const uint8_t *>(dst.base) + dstStride * H;
        for (size_t i = 0; i < 256; ++i) CHECK(tail[i] == 0x5a);
    }
    {
        constexpr uint32_t W = 19, H = 5;
        constexpr size_t srcStride = 92, dstStride = 80;
        MappedPages src(4096), dst(4096);
        std::memset(dst.base, 0x6b, dst.bytes);
        for (uint32_t y = 0; y < H; ++y) {
            auto *row = reinterpret_cast<uint32_t *>(static_cast<uint8_t *>(src.base) + y * srcStride);
            for (uint32_t x = 0; x < W; ++x)
                row[x] = ((x & 0x3fu) << 24) | ((y * 41u) << 16) | ((x * 11u) << 8) | ((x ^ y) & 0xffu);
        }
        xmetal::scanout::Presenter p(device, {dst.base, dst.bytes, dstStride, W, H});
        CHECK(p.ready());
        CHECK(p.present({src.base, src.bytes, srcStride, W, H, 11, NGP_BGRX8888}) ==
              xmetal::scanout::PresentResult::Ok);
        CHECK(!strcmp(p.diagnostics().path, "opaque_strided_cs"));
        for (uint32_t y = 0; y < H; ++y) {
            const auto *srow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(src.base) + y * srcStride);
            const auto *drow = reinterpret_cast<const uint32_t *>(static_cast<const uint8_t *>(dst.base) + y * dstStride);
            for (uint32_t x = 0; x < W; ++x) CHECK(drow[x] == (srow[x] | 0xff000000u));
            const auto *pad = reinterpret_cast<const uint8_t *>(drow + W);
            for (size_t b = 0; b < dstStride - W * 4; ++b) CHECK(pad[b] == 0x6b);
        }
    }

    // D. Every half pattern in each RGB channel, independent alpha, old and new paths.
    {
        constexpr uint32_t W = 256, H = 256;
        constexpr size_t srcStride = W * 8; // 2048 (aligned to 64/256)
        constexpr size_t dstStride = W * 4; // 1024
        MappedPages src(srcStride * H);
        MappedPages dst(dstStride * H);
        auto *halfs = static_cast<uint16_t *>(src.base);
        for (uint32_t i = 0; i < 65536u; ++i) {
            halfs[i * 4 + 0] = static_cast<uint16_t>(i);
            halfs[i * 4 + 1] = static_cast<uint16_t>((i * 257u + 13u) & 0xffffu);
            halfs[i * 4 + 2] = static_cast<uint16_t>((i ^ 0xa55au) & 0xffffu);
            halfs[i * 4 + 3] = static_cast<uint16_t>((i * 17u) & 0xffffu);
        }

        xmetal::scanout::Presenter presenter(device, {dst.base, dst.bytes, dstStride, W, H});
        CHECK(presenter.ready() && presenter.hasConvertRender());

        for (bool encoded : {false, true}) {
            std::memset(dst.base, 0x33, dstStride * H);
            const uint32_t fmt = encoded ? NGP_RGBA16F_ENCODED : NGP_RGBA16F_LINEAR;
            CHECK(presenter.present({src.base, src.bytes, srcStride, W, H, 3, fmt}) ==
                  xmetal::scanout::PresentResult::Ok);
            CHECK(!strcmp(presenter.diagnostics().path, encoded ? "encoded_cs" : "convert_fs"));
            const auto *out = static_cast<const uint32_t *>(dst.base);
            for (uint32_t i = 0; i < 65536u; ++i) {
                const uint32_t rv = native_half::code(halfs[i * 4 + 0], encoded);
                const uint32_t gv = native_half::code(halfs[i * 4 + 1], encoded);
                const uint32_t bv = native_half::code(halfs[i * 4 + 2], encoded);
                const uint32_t expected = 0xff000000u | (rv << 16) | (gv << 8) | bv;
                if (out[i] != expected) {
                    std::fprintf(stderr, "mismatch encoded=%d idx=%u r=0x%04x g=0x%04x b=0x%04x got=0x%08x exp=0x%08x\n",
                                 (int)encoded, i, halfs[i * 4 + 0], halfs[i * 4 + 1], halfs[i * 4 + 2],
                                 out[i], expected);
                    std::abort();
                }
            }
        }
        // Padded destination forces the original encoded fragment path.
        // Compare the two GPU paths and the guard bytes at every row end.
        constexpr size_t wide = dstStride + 256;
        MappedPages padded(wide * H);
        std::memset(padded.base,0x5a,padded.bytes);
        xmetal::scanout::Presenter reference(device,{padded.base,padded.bytes,wide,W,H});
        CHECK(reference.present({src.base,src.bytes,srcStride,W,H,1,NGP_RGBA16F_ENCODED}) ==
              xmetal::scanout::PresentResult::Ok);
        CHECK(!strcmp(reference.diagnostics().path,"convert_fs"));
        for (size_t y=0; y<H; ++y) {
            const auto *row = static_cast<const uint8_t *>(padded.base)+wide*y;
            CHECK(!std::memcmp(row,static_cast<const uint8_t *>(dst.base)+dstStride*y,dstStride));
            for (size_t x=dstStride; x<wide; ++x) CHECK(row[x]==0x5a);
        }
    }

    // E. The actual panel leaves 32 pixels after the last complete group.
    // Also exercise short tails where the last dispatch overlaps 63 lanes.
    uint8_t codes[65536];
    for (unsigned i=0; i<65536; ++i) codes[i]=native_half::code(uint16_t(i),true);
    CHECK(codes[0x3800]==128 && native_half::code(0x3800,false)==188);
    for (uint32_t w : {64u,65u,127u,1272u}) {
        const uint32_t h=w==1272 ? 2772 : 1;
        const size_t n=size_t(w)*h;
        MappedPages src(n*8+256),dst(n*4+256);
        auto *raw=static_cast<uint16_t *>(src.base);
        auto *out=static_cast<uint32_t *>(dst.base);
        std::memset(raw,0xa5,src.bytes);
        std::memset(out,0x7d,dst.bytes);
        for (size_t i=0; i<n; ++i) {
            raw[4*i]=uint16_t(i);
            raw[4*i+1]=uint16_t(i*73+0x3800);
            raw[4*i+2]=uint16_t(i^0x3c00);
            raw[4*i+3]=uint16_t(i*127);
        }
        xmetal::scanout::Presenter p(device,{dst.base,dst.bytes,w*4,w,h});
        CHECK(p.present({src.base,src.bytes,w*8,w,h,1,NGP_RGBA16F_ENCODED}) ==
              xmetal::scanout::PresentResult::Ok);
        CHECK(!strcmp(p.diagnostics().path,"encoded_cs"));
        for (size_t i=0; i<n; ++i) {
            CHECK(raw[4*i]==uint16_t(i) && raw[4*i+1]==uint16_t(i*73+0x3800) &&
                  raw[4*i+2]==uint16_t(i^0x3c00) && raw[4*i+3]==uint16_t(i*127));
            CHECK(out[i]==(0xff000000u | (uint32_t(codes[raw[4*i]])<<16) |
                           (uint32_t(codes[raw[4*i+1]])<<8) | codes[raw[4*i+2]]));
        }
        for (size_t i=n; i<dst.bytes/4; ++i) CHECK(out[i]==0x7d7d7d7du);
        for (size_t i=n*4; i<src.bytes/2; ++i) CHECK(raw[i]==0xa5a5);
    }

    std::printf("PASS Apple Reference scanout (65536 linear and encoded patterns, GPU LUT vs packed, panel and tail guards)\n");
}
#endif

} // namespace

int main()
{
    @autoreleasepool {
        testBootArgParser();
        testClientImages();
        testTimingWindow();
        testPosterRedirect();
#if defined(XMETAL_APPLE_REFERENCE)
        runAppleReferenceTests();
#else
        runXMetalHostTests();
#endif
    }
    return 0;
}
