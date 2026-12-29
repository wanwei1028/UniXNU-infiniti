// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../xMetalIOSurface.h"
#import "../RecordedWork.hpp"
#import "../NativePrograms.hpp"
#import "../NativeImage.hpp"
#import "../NativeTextureFormat.hpp"
#include "A840IndirectCompute.hpp"
#include "A840Context.hpp"
#include "TimelineChannel.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>
#include <sys/mman.h>
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air = xmetal::air;
namespace cs = sm8850gpu::compute;

@interface xMetalDevice (IndirectTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (IndirectTest)
- (BOOL)isIndirectCompute;
- (const air::GeneralComputeLayout *)generalTemplate;
- (const air::IndirectComputeLayout *)indirectTemplate;
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end
@interface xMetalTexture (IndirectTest)
@property(nonatomic, readonly) MTLResourceID gpuResourceID;
@end

namespace {
constexpr uint64_t descAddr(const uint32_t *w)
{
    return uint64_t(w[0]) | (uint64_t(w[1] & 0x1ffffu) << 32);
}

struct ParsedIndirectIB {
    uint32_t ntex = 0, nsamp = 0, nuav = 0;
    uint32_t tsize = 0, usize = 0;
    uint32_t wie1 = 0, shared = 0;
    uint32_t gx = 0, gy = 0, gz = 0;
    uint32_t lx = 0, ly = 0, lz = 0;
    uint64_t codeAddr = 0, tableAddr = 0, samplersAddr = 0, uavAddr = 0, driverAddr = 0;
    bool hasDriverParams = false;
    bool isIndirectCompute = false;
};

ParsedIndirectIB parseIndirectIB(HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib)
{
    ParsedIndirectIB out{};
    const auto &cmdBo = h.bo(ib.handle);
    CHECK(cmdBo.permissions == 1 && cmdBo.va == ib.iova && ib.bytes <= cmdBo.bytes && !(ib.bytes & 3));
    const auto *cmd = static_cast<const uint32_t *>(cmdBo.data);
    const size_t words = ib.bytes / 4;
    if (words < sm8850gpu::context::prefixWords) return out;
    const auto &prefix = sm8850gpu::context::prefix;
    if (!std::equal(prefix.begin(), prefix.end(), cmd)) return out;

    const auto *end = cmd + words;
    auto findPkt4 = [&](uint32_t reg, uint32_t n) -> const uint32_t * {
        const uint32_t hdr = cs::detail::pkt4(reg, n);
        const auto *p = std::find(cmd + sm8850gpu::context::prefixWords, end, hdr);
        return (p != end && size_t(end - p) > n) ? p : nullptr;
    };
    const auto *cfg = findPkt4(0xa9bb, 2);
    const auto *wie = findPkt4(0xa9c2, 2);
    const auto *pc = findPkt4(0xa9b3, 7);
    const auto *tsize = findPkt4(0xa9ba, 1);
    const auto *uavBase = findPkt4(0xa9f8, 2);
    const auto *usize = findPkt4(0xaa00, 1);
    const auto *nd = findPkt4(0xa9d4, 12);
    if (!cfg || !wie || !pc || !tsize || !uavBase || !usize || !nd) return out;

    out.isIndirectCompute = true;
    const auto *control = findPkt4(0xa9b0, 2);
    CHECK(control);
    out.shared = control[2];
    out.ntex = (cfg[1] >> 9) & 0xffu;
    out.nsamp = (cfg[1] >> 17) & 0x1fu;
    out.nuav = (cfg[1] >> 22) & 0xffu;
    out.wie1 = wie[2];
    out.codeAddr = uint64_t(pc[2]) | (uint64_t(pc[3]) << 32);
    out.tsize = tsize[1];
    out.uavAddr = uint64_t(uavBase[1]) | (uint64_t(uavBase[2]) << 32);
    out.usize = usize[1];
    const uint32_t local = nd[12];
    out.lx = ((local >> 2) & 0x3ffu) + 1;
    out.ly = ((local >> 12) & 0x3ffu) + 1;
    out.lz = ((local >> 22) & 0x3ffu) + 1;
    out.gx = nd[9];
    out.gy = nd[10];
    out.gz = nd[11];
    CHECK(nd[2] == out.gx * out.lx && nd[4] == out.gy * out.ly && nd[6] == out.gz * out.lz);
    CHECK(nd[13] == sm8850gpu::pkt7(0x33, 4) && nd[14] == 0 &&
          nd[15] == out.gx && nd[16] == out.gy && nd[17] == out.gz);

    if (out.ntex) {
        const auto *sbase = findPkt4(0xa9e2, 2);
        const auto *tbase = findPkt4(0xa9e6, 2);
        CHECK(sbase && tbase);
        out.samplersAddr = uint64_t(sbase[1]) | (uint64_t(sbase[2]) << 32);
        out.tableAddr = uint64_t(tbase[1]) | (uint64_t(tbase[2]) << 32);
    }

    const uint32_t uboHdr = sm8850gpu::pkt7(0x34, 7);
    const auto *ubo = std::find(cmd + sm8850gpu::context::prefixWords, end, uboHdr);
    if (ubo != end && size_t(end - ubo) >= 8) {
        CHECK(ubo[1] == ((2u << 14) | (13u << 18) | (2u << 22)));
        CHECK(ubo[2] == 0 && ubo[3] == 0 && ubo[4] == 0 && ubo[5] == 0);
        CHECK((ubo[7] >> 17) == 4u);
        out.hasDriverParams = true;
        out.driverAddr = uint64_t(ubo[6]) | (uint64_t(ubo[7] & 0x1ffffu) << 32);
    }
    return out;
}

xMetalLibrary *loadLibrary(xMetalDevice *device, const char *path)
{
    auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    CHECK(data.length > 0);
    auto region = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *err = nil;
    auto lib = [device newLibraryWithData:region error:&err];
    CHECK(lib && !err);
    return lib;
}

xMetalTexture *makeTex1D(xMetalDevice *d, MTLPixelFormat fmt, NSUInteger w)
{
    auto td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType1D;
    td.pixelFormat = fmt;
    td.width = w;
    td.height = 1;
    td.depth = 1;
    td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto t = [d newTextureWithDescriptor:td];
    CHECK(t && t.textureType == MTLTextureType1D && t.height == 1);
    return t;
}

xMetalTexture *makeTex2D(xMetalDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                         MTLTextureUsage usage, MTLStorageMode mode = MTLStorageModeShared)
{
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = mode;
    td.usage = usage;
    auto t = [d newTextureWithDescriptor:td];
    CHECK(t && t.textureType == MTLTextureType2D);
    return t;
}

xMetalTexture *makeTex3D(xMetalDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, NSUInteger depth)
{
    auto td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = fmt;
    td.width = w;
    td.height = h;
    td.depth = depth;
    td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto t = [d newTextureWithDescriptor:td];
    CHECK(t && t.textureType == MTLTextureType3D && t.depth == depth);
    return t;
}

// Serial HostChannel wrapper supporting arbitrary compute IBs + per-submission inspection hook.
struct SerialInspectChannel final : Channel {
    HostChannel host;
    std::function<void(HostChannel &, const NativeAdrenoAbiSubmit &)> onWait;
    explicit SerialInspectChannel(Events &e) : host(e) { host.allowBatch = true; }
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t, p, n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t, p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t len, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, len, out, bytes);
        NativeAdrenoAbiWaitFence req{};
        CHECK(host.busy && in && len == sizeof(req) && !out && !bytes);
        std::memcpy(&req, in, len);
        CHECK(req.fence == host.events.submissions && req.timeout_ns >= 1000);
        ++host.events.waits;
        if (onWait) onWait(host, host.batch);
        host.busy = false;
        return kIOReturnSuccess;
    }
};

// Staged no-copy import channel to test syncSurfaces writeback failure on second output.
struct ImportChannel final : Channel {
    TimelineChannel timeline;
    bool failImport = false;
    bool concurrentWait() const override { return true; }
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return timeline.map(t, p, n); }
    IOReturn unmap(uint32_t t, void *p) override { return timeline.unmap(t, p); }
    IOReturn close() override { return timeline.close(); }
    IOReturn call(uint32_t method, const void *in, size_t len, void *out, size_t bytes) override
    {
        if (method == NativeAdrenoMethodBoImport && failImport) return kIOReturnNotPermitted;
        return timeline.call(method, in, len, out, bytes);
    }
};

struct SyntheticBundle {
    xMetalBuffer *b1, *b3, *b6, *b8, *b9, *b15;
    xMetalTexture *in1, *in2, *inExtra;
    xMetalTexture *lut0_1d, *lut0_3d, *lut1_1d, *lut1_3d;
    xMetalTexture *out0, *out1;
    id<MTLArgumentEncoder> enc1, enc3, enc6, enc8, enc9;
};

SyntheticBundle makeSyntheticResources(xMetalDevice *d, xMetalFunction *fn, bool useAux,
                                       MTLPixelFormat out0Fmt = MTLPixelFormatRGBA16Float,
                                       MTLPixelFormat out1Fmt = MTLPixelFormatRGBA8Unorm)
{
    SyntheticBundle r{};
    r.enc1 = [fn newArgumentEncoderWithBufferIndex:1];
    r.enc3 = [fn newArgumentEncoderWithBufferIndex:3];
    r.enc6 = [fn newArgumentEncoderWithBufferIndex:6];
    r.enc8 = [fn newArgumentEncoderWithBufferIndex:8];
    r.enc9 = useAux ? [fn newArgumentEncoderWithBufferIndex:9] : nil;
    CHECK(r.enc1 && r.enc3 && r.enc6 && r.enc8 && (!useAux || r.enc9));
    if (!useAux) CHECK(![fn newArgumentEncoderWithBufferIndex:9]);

    r.b1 = [d newBufferWithLength:r.enc1.encodedLength options:MTLResourceStorageModeShared];
    r.b3 = [d newBufferWithLength:r.enc3.encodedLength options:MTLResourceStorageModeShared];
    r.b6 = [d newBufferWithLength:r.enc6.encodedLength options:MTLResourceStorageModeShared];
    r.b8 = [d newBufferWithLength:r.enc8.encodedLength options:MTLResourceStorageModeShared];
    r.b9 = useAux ? [d newBufferWithLength:r.enc9.encodedLength options:MTLResourceStorageModeShared] : nil;
    r.b15 = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
    CHECK(r.b1 && r.b3 && r.b6 && r.b8 && (!useAux || r.b9) && r.b15);

    r.in1 = makeTex2D(d, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderRead);
    r.in2 = makeTex2D(d, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderRead);
    r.inExtra = useAux ? makeTex2D(d, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderRead) : nil;
    r.lut0_1d = makeTex1D(d, MTLPixelFormatRGBA16Float, 16);
    r.lut0_3d = makeTex3D(d, MTLPixelFormatRGBA16Float, 4, 4, 4);
    r.lut1_1d = makeTex1D(d, MTLPixelFormatRGBA16Float, 16);
    r.lut1_3d = makeTex3D(d, MTLPixelFormatRGBA16Float, 4, 4, 4);
    r.out0 = makeTex2D(d, out0Fmt, 16, 16, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    r.out1 = makeTex2D(d, out1Fmt, 16, 16, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    [r.enc1 setArgumentBuffer:(id)r.b1 offset:0];
    [r.enc1 setTexture:(id)r.in1 atIndex:1];
    [r.enc1 setTexture:(id)r.in2 atIndex:2];
    *static_cast<uint8_t *>([r.enc1 constantDataAtIndex:3]) = 1;
    *static_cast<uint16_t *>([r.enc1 constantDataAtIndex:4]) = 64;
    *static_cast<uint8_t *>([r.enc1 constantDataAtIndex:5]) = 0;

    [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
    [r.enc3 setTexture:(id)r.out0 atIndex:1];
    [r.enc3 setTexture:(id)r.out1 atIndex:2];

    [r.enc6 setArgumentBuffer:(id)r.b6 offset:0];
    [r.enc6 setTexture:(id)r.lut0_1d atIndex:7];
    [r.enc6 setTexture:(id)r.lut0_3d atIndex:9];

    [r.enc8 setArgumentBuffer:(id)r.b8 offset:0];
    [r.enc8 setTexture:(id)r.lut1_1d atIndex:7];
    [r.enc8 setTexture:(id)r.lut1_3d atIndex:9];

    if (useAux) {
        [r.enc9 setArgumentBuffer:(id)r.b9 offset:0];
        [r.enc9 setTexture:(id)r.inExtra atIndex:1];
    }
    struct SmallParams { uint8_t tag; uint8_t pad; uint16_t bias; } params{0, 0, 64};
    std::memcpy(r.b15.contents, &params, sizeof(params));
    return r;
}

void encodeSynthetic(xMetalComputeCommandEncoder *enc, xMetalComputePipelineState *pso,
                     const SyntheticBundle &r, bool useAux, bool useInlineB15,
                     MTLSize groups, MTLSize threads)
{
    [enc setComputePipelineState:pso];
    [enc setBuffer:r.b1 offset:0 atIndex:1];
    [enc setBuffer:r.b3 offset:0 atIndex:3];
    [enc setBuffer:r.b6 offset:0 atIndex:6];
    [enc setBuffer:r.b8 offset:0 atIndex:8];
    if (useAux) [enc setBuffer:r.b9 offset:0 atIndex:9];
    if (useInlineB15) {
        struct SmallParams { uint8_t tag; uint8_t pad; uint16_t bias; } params{1, 0, 128};
        [enc setBytes:&params length:sizeof(params) atIndex:15];
    } else {
        [enc setBuffer:r.b15 offset:0 atIndex:15];
    }
    id<MTLResource> __unsafe_unretained reads[7] = {
        (id)r.in1, (id)r.in2, (id)r.lut0_1d, (id)r.lut0_3d, (id)r.lut1_1d, (id)r.lut1_3d, (id)r.inExtra
    };
    [enc useResources:reads count:(useAux ? 7 : 6) usage:MTLResourceUsageRead];
    id<MTLResource> __unsafe_unretained writes[2] = {(id)r.out0, (id)r.out1};
    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
    [enc dispatchThreadgroups:groups threadsPerThreadgroup:threads];
}

// ---------------------------------------------------------------------------
// 1. Real iOS 27 ImageIO xdr::convert_image_to_image_reduce end-to-end test
// ---------------------------------------------------------------------------
// The tile-size specialization must be at least the local X extent.
// A smaller value takes the AIR's early exit and never samples or writes.
void testSparseCoreImage(const char *path)
{
    Events events;
    @autoreleasepool {
        auto ch=std::make_unique<SerialInspectChannel>(events);
        auto *cap=ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        auto device=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib=loadLibrary(device,path);
        auto queue=[device newCommandQueue];
        auto src=makeTex2D(device,MTLPixelFormatRGBA16Float,64,64,MTLTextureUsageShaderRead);
        auto dst=makeTex2D(device,MTLPixelFormatRGBA16Float,64,64,MTLTextureUsageShaderWrite);
        CHECK(lib && queue && src && dst);
        for (NSString *kernel in @[@"sparserendering_xhlrb_scan",@"sparserendering_xhlrb_diffuse",
                                   @"sparserendering_xhlrb_copy_back"]) @autoreleasepool {
            auto values=[xMetalFunctionConstantValues new];
            const uint16_t side=16, high=0x3c00, low=0;
            [values setConstantValue:&side type:MTLDataTypeUShort atIndex:0];
            if (![kernel hasSuffix:@"copy_back"]) {
                for (unsigned i=1;i<=4;++i)
                    [values setConstantValue:i<3 ? &high : &low type:MTLDataTypeHalf atIndex:i];
            }
            NSError *error=nil;
            auto fn=[lib newFunctionWithName:kernel constantValues:values error:&error];
            auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
            if (error) NSLog(@"%@ %@",kernel,error);
            CHECK(pso && !error && pso.generalTemplate);
            const auto &layout=*pso.generalTemplate;
            CHECK(layout.samples.size()==1 && layout.samples[0].index==0);
            auto cmd=[queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            for (const auto &b:layout.buffers) {
                auto buf=[device newBufferWithLength:std::max(b.minimumBytes,65536u) options:0];
                CHECK(buf);
                [enc setBuffer:buf offset:0 atIndex:b.index];
            }
            [enc setTexture:src atIndex:0];
            if (!layout.storages.empty()) [enc setTexture:dst atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            bool submitted=false;
            cap->onWait=[&](HostChannel &h,const NativeAdrenoAbiSubmit &batch){
                CHECK(batch.buffer_count==1);
                const auto ib=parseIndirectIB(h,batch.buffers[0]);
                CHECK(ib.ntex==1 && ib.nuav==layout.buffers.size()+layout.storages.size());
                CHECK(ib.lx==8 && ib.ly==8 && ib.lz==1 && ib.codeAddr);
                auto tex=reinterpret_cast<const uint32_t *>(h.translate(ib.tableAddr,64,1));
                CHECK(descAddr(tex)==src.backing->gpuAddress());
                submitted=true;
            };
            [cmd commit];
            [cmd waitUntilCompleted];
            cap->onWait=nullptr;
            if (cmd.error) NSLog(@"%@ %@",kernel,cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && submitted);
        }
    }
    CHECK(events.waitForClose() && events.allocations==events.frees && !events.abandoned);
    puts("PASS CoreImage sparse scan, diffuse and copy-back, 16-pixel tile, 8x8 PM4 and texture addresses");
}

void testRealImageIO(const char *imageioPath)
{
    Events events;
    @autoreleasepool {
    auto ch = std::make_unique<SerialInspectChannel>(events);
    auto *cap = ch.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session));
    auto device = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto lib = loadLibrary(device, imageioPath);
    auto queue = [device newCommandQueue];
    CHECK(device && lib && queue);

    NSString *fnName = @"xdr::convert_image_to_image_reduce";
    unsigned encoderCount = 0;

    // 6 constant combos x 4 argument encoders = 24/24 argument encoders + 6 PSOs!
    xMetalComputePipelineState *psos[2][3]{};
    xMetalFunction *fns[2][3]{};
    const uint16_t sides[3] = {1, 2, 4};

    for (unsigned qi = 0; qi < 2; ++qi) {
        for (unsigned si = 0; si < 3; ++si) {
            const uint16_t side[2] = {sides[si], sides[si]};
            const bool q = qi != 0;
            auto values = [xMetalFunctionConstantValues new];
            [values setConstantValue:side type:MTLDataTypeUShort2 atIndex:1];
            [values setConstantValue:&q type:MTLDataTypeBool atIndex:2];
            NSError *err = nil;
            auto fn = [lib newFunctionWithName:fnName constantValues:values error:&err];
            CHECK(fn && !err && !fn.functionConstantsDictionary.count);
            fns[qi][si] = fn;

            const NSUInteger expectedSlots[4] = {1, 3, 6, 8};
            const NSUInteger expectedSizes[4] = {144, 128, 384, 384};
            for (unsigned bi = 0; bi < 4; ++bi) {
                auto enc = [fn newArgumentEncoderWithBufferIndex:expectedSlots[bi]];
                CHECK(enc && enc.encodedLength == expectedSizes[bi] && enc.alignment == 16);
                ++encoderCount;
            }

            auto pso = [device newComputePipelineStateWithFunction:fn error:&err];
            CHECK(pso && !err && pso.isIndirectCompute && pso.threadExecutionWidth == 32);
            CHECK(pso.maxTotalThreadsPerThreadgroup == 1024 && !pso.staticThreadgroupMemoryLength);
            const auto *tpl = pso.indirectTemplate;
            CHECK(tpl && tpl->buffers.size() == 6 && tpl->samples.size() == 10 && tpl->storages.size() == 2);
            psos[qi][si] = pso;
        }
    }
    CHECK(encoderCount == 24);

    // Build real textures + buffers matching ImageIO's exact 6 buffers, 10 samples, 2 storages.
    auto in0 = makeTex2D(device, MTLPixelFormatRGBA16Float, 64, 64, MTLTextureUsageShaderRead);
    auto in1 = makeTex2D(device, MTLPixelFormatRGBA16Float, 64, 64, MTLTextureUsageShaderRead);
    auto out0 = makeTex2D(device, MTLPixelFormatRGBA16Float, 64, 64, MTLTextureUsageShaderWrite);
    auto out1 = makeTex2D(device, MTLPixelFormatRGBA32Float, 64, 64, MTLTextureUsageShaderWrite);
    xMetalTexture *luts1D[6]{};
    for (unsigned i = 0; i < 6; ++i) luts1D[i] = makeTex1D(device, MTLPixelFormatR32Float, 256);
    xMetalTexture *luts3D[2] = {
        makeTex3D(device, MTLPixelFormatRGBA16Float, 33, 33, 33),
        makeTex3D(device, MTLPixelFormatRGBA16Float, 33, 33, 33),
    };

    auto b1 = [device newBufferWithLength:144 options:MTLResourceStorageModeShared];
    auto b3 = [device newBufferWithLength:128 options:MTLResourceStorageModeShared];
    auto b6 = [device newBufferWithLength:384 options:MTLResourceStorageModeShared];
    auto b8 = [device newBufferWithLength:384 options:MTLResourceStorageModeShared];
    auto b16 = [device newBufferWithLength:16 options:MTLResourceStorageModeShared];
    auto b15 = [device newBufferWithLength:4 options:MTLResourceStorageModeShared];
    CHECK(b1 && b3 && b6 && b8 && b16 && b15);

    // Encode argument buffers using ImageIO's real argument encoders for side=1,2,4.
    for (unsigned si = 0; si < 3; ++si) {
        auto fn = fns[0][si];
        auto pso = psos[0][si];
        auto e1 = [fn newArgumentEncoderWithBufferIndex:1];
        auto e3 = [fn newArgumentEncoderWithBufferIndex:3];
        auto e6 = [fn newArgumentEncoderWithBufferIndex:6];
        auto e8 = [fn newArgumentEncoderWithBufferIndex:8];
        [e1 setArgumentBuffer:(id)b1 offset:0];
        [e1 setTexture:(id)in0 atIndex:1];
        [e1 setTexture:(id)in1 atIndex:2];
        [e3 setArgumentBuffer:(id)b3 offset:0];
        [e3 setTexture:(id)out0 atIndex:1];
        [e3 setTexture:(id)out1 atIndex:2];
        [e6 setArgumentBuffer:(id)b6 offset:0];
        [e6 setTexture:(id)luts1D[0] atIndex:11];
        [e6 setTexture:(id)luts1D[1] atIndex:25];
        [e6 setTexture:(id)luts3D[0] atIndex:26];
        [e6 setTexture:(id)luts1D[2] atIndex:37];
        [e8 setArgumentBuffer:(id)b8 offset:0];
        [e8 setTexture:(id)luts1D[3] atIndex:16];
        [e8 setTexture:(id)luts3D[1] atIndex:17];
        [e8 setTexture:(id)luts1D[4] atIndex:28];
        [e8 setTexture:(id)luts1D[5] atIndex:39];

        const uint32_t expectedLocal = si == 0 ? 16u : 32u;
        const bool expectDriverParams = sides[si] != 1;
        bool inspected = false;
        uint64_t seenCodeVA = 0;

        cap->onWait = [&](HostChannel &h, const NativeAdrenoAbiSubmit &batch) {
            CHECK(batch.buffer_count == 1);
            const auto parsed = parseIndirectIB(h, batch.buffers[0]);
            CHECK(parsed.isIndirectCompute);
            CHECK(parsed.ntex == 10 && parsed.nsamp == 10 && parsed.nuav == 8);
            CHECK(parsed.tsize == 10 && parsed.usize == 8);
            CHECK(parsed.lx == expectedLocal && parsed.ly == 1 && parsed.lz == 1);
            CHECK(parsed.gx == 4 && parsed.gy == 4 && parsed.gz == 1);
            CHECK(parsed.wie1 == (expectDriverParams ? 0x1fcu : 0x81fcu));
            CHECK(parsed.hasDriverParams == expectDriverParams);
            if (expectDriverParams) {
                const auto *dp = reinterpret_cast<const uint32_t *>(h.translate(parsed.driverAddr, 64, 1));
                CHECK(dp[0] == 4 && dp[1] == 4 && dp[2] == 1 && dp[3] == 3 &&
                      dp[7] == 64 && dp[8] == expectedLocal && dp[9] == 1 && dp[10] == 1 && dp[11] == 6);
            }
            // Verify 6 SSBOs + 2 storage images in UAV table.
            const auto *uav = reinterpret_cast<const uint32_t *>(h.translate(parsed.uavAddr, 8 * 64, 1));
            const uint64_t expectedBufVAs[6] = {
                b1.gpuAddress, b3.gpuAddress, b6.gpuAddress, b8.gpuAddress, b16.gpuAddress, b15.gpuAddress
            };
            const uint32_t expectedBufDwords[6] = {144 / 4, 128 / 4, 384 / 4, 384 / 4, 16 / 4, 4 / 4};
            for (unsigned i = 0; i < 6; ++i) {
                CHECK(descAddr(uav + 16 * i) == expectedBufVAs[i]);
                CHECK(uav[16 * i + 2] == expectedBufDwords[i]);
            }
            CHECK(descAddr(uav + 16 * 6) == out0.backing->gpuAddress());
            CHECK(descAddr(uav + 16 * 7) == out1.backing->gpuAddress());

            // Verify all 10 sampled textures (2x2D + 6x1D + 2x3D) and 10 replicated samplers.
            const auto *texTable = reinterpret_cast<const uint32_t *>(h.translate(parsed.tableAddr, 10 * 64, 1));
            const uint64_t expectedTexVAs[10] = {
                in0.backing->gpuAddress(), in1.backing->gpuAddress(),
                luts1D[0].backing->gpuAddress(), luts1D[1].backing->gpuAddress(),
                luts3D[0].backing->gpuAddress(), luts1D[2].backing->gpuAddress(),
                luts1D[3].backing->gpuAddress(), luts3D[1].backing->gpuAddress(),
                luts1D[4].backing->gpuAddress(), luts1D[5].backing->gpuAddress(),
            };
            for (unsigned i = 0; i < 10; ++i) CHECK(descAddr(texTable + 16 * i) == expectedTexVAs[i]);
            // Verify 3D descriptors match bindLayeredImage(is3D=true).
            for (unsigned idx3d : {4u, 7u}) {
                auto *t3 = idx3d == 4u ? luts3D[0] : luts3D[1];
                xmetal::a8xx::ImageSpec spec{xmetal::a8xx::Format::RGBA16Float, xmetal::a8xx::Placement::Linear,
                                             33, 33, xmetal::a8xx::Sampled, 1, uint32_t(t3.bytesPerRow)};
                xmetal::a8xx::ImageView refView{};
                CHECK(xmetal::a8xx::bindLayeredImage(spec, t3.backing->gpuAddress(), t3.backing->length(), 33, true, refView));
                CHECK(std::equal(refView.sampled.begin(), refView.sampled.end(), texTable + 16 * idx3d));
            }
            const auto *sampTable = reinterpret_cast<const uint32_t *>(h.translate(parsed.samplersAddr, 10 * 16, 1));
            CHECK(sampTable[0] != 0);
            for (unsigned i = 1; i < 10; ++i)
                CHECK(std::memcmp(sampTable, sampTable + 4 * i, 16) == 0);

            seenCodeVA = parsed.codeAddr;
            inspected = true;
        };

        // Dispatch twice with identical (local, formats) to verify variant cache reuse!
        uint64_t firstCodeVA = 0;
        for (unsigned repeat = 0; repeat < 2; ++repeat) {
            inspected = false;
            auto cmd = [queue commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:b1 offset:0 atIndex:1];
            [enc setBuffer:b3 offset:0 atIndex:3];
            [enc setBuffer:b6 offset:0 atIndex:6];
            [enc setBuffer:b8 offset:0 atIndex:8];
            [enc setBuffer:b16 offset:0 atIndex:16];
            [enc setBuffer:b15 offset:0 atIndex:15];
            id<MTLResource> __unsafe_unretained reads[10] = {
                (id)in0, (id)in1, (id)luts1D[0], (id)luts1D[1], (id)luts3D[0], (id)luts1D[2],
                (id)luts1D[3], (id)luts3D[1], (id)luts1D[4], (id)luts1D[5]
            };
            [enc useResources:reads count:10 usage:MTLResourceUsageRead];
            id<MTLResource> __unsafe_unretained writes[2] = {(id)out0, (id)out1};
            [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
            [enc dispatchThreadgroups:MTLSizeMake(4, 4, 1)
                threadsPerThreadgroup:MTLSizeMake(expectedLocal, 1, 1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && inspected && seenCodeVA);
            if (repeat == 0) firstCodeVA = seenCodeVA;
            else CHECK(seenCodeVA == firstCodeVA); // Exact variant cache hit!
        }
        CHECK(pso.allocatedSize > 0);
    }
    cap->onWait = nullptr;
    // Use the same typed (1,1) reduction extent and workgroup sizes as the
    // seven-library probe. Exercise every indirect entry through the driver
    // and inspect the emitted tables, including the 16-sample/4-output case.
    struct Family { NSString *name; unsigned buffers, samples, outputs; };
    const Family families[] = {
        {@"convert_image_to_image", 6, 10, 2},
        {@"convert_gainmap_image_to_image", 8, 12, 2},
        {@"convert_image_to_gainmap_image", 9, 14, 4},
        {@"convert_gainmap_image_to_gainmap_image", 12, 16, 4},
        {@"compute_gainmap", 8, 12, 2},
        {@"compute_gainmap_image", 10, 16, 4},
    };
    xMetalTexture *outputs[4]{};
    for (auto &output : outputs)
        output = makeTex2D(device, MTLPixelFormatRGBA8Unorm, 64, 64, MTLTextureUsageShaderWrite);
    unsigned submitted = 0;
    for (const auto &family : families) {
        for (NSString *suffix in @[@"reduce", @"loop", @"quad_loop", @"block"]) @autoreleasepool {
            const bool tile = [suffix isEqualToString:@"block"];
            const uint32_t side = tile ? 16 : 8, grid = (side << 16) | side;
            NSError *error = nil;
            auto name = [NSString stringWithFormat:@"xdr::%@_%@", family.name, suffix];
            const uint16_t extent[2] = {1, 1};
            const bool quad = false;
            auto values = [xMetalFunctionConstantValues new];
            [values setConstantValue:extent type:MTLDataTypeUShort2 atIndex:1];
            if ([suffix isEqualToString:@"reduce"])
                [values setConstantValue:&quad type:MTLDataTypeBool atIndex:2];
            auto fn = [lib newFunctionWithName:name constantValues:values error:&error];
            CHECK(fn && !error);
            auto pso = [device newComputePipelineStateWithFunction:fn error:&error];
            CHECK(pso && !error && pso.indirectTemplate && pso.threadExecutionWidth == 32);
            const auto &tpl = *pso.indirectTemplate;
            CHECK(tpl.buffers.size() == family.buffers && tpl.samples.size() == family.samples &&
                  tpl.storages.size() == family.outputs);
            CHECK(tpl.imageblockSampleLength == (tile ? family.outputs * 8 : 0));
            if (tile) {
                CHECK(tpl.extentBuffer == 15 && pso.requiredThreadsPerThreadgroup.width == side &&
                      pso.requiredThreadsPerThreadgroup.height == side && pso.requiredThreadsPerThreadgroup.depth == 1);
                CHECK([pso imageblockMemoryLengthForDimensions:MTLSizeMake(side,side,1)] == family.outputs * 2048);
            }
            auto cmd = [queue commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            if (tile) [enc setImageblockWidth:side height:side];
            xMetalBuffer *buf[31]{};
            id<MTLArgumentEncoder> args[31]{};
            for (const auto &b : tpl.buffers) {
                CHECK(b.index < 31 && b.minimumBytes && !buf[b.index]);
                buf[b.index] = [device newBufferWithLength:(b.minimumBytes + 3u) & ~3u
                                                   options:MTLResourceStorageModeShared];
                CHECK(buf[b.index]);
                [enc setBuffer:buf[b.index] offset:0 atIndex:b.index];
                if (b.argumentBuffer) {
                    args[b.index] = (id)[fn newArgumentEncoderWithBufferIndex:b.index];
                    CHECK(args[b.index] && args[b.index].encodedLength == b.minimumBytes);
                    [args[b.index] setArgumentBuffer:(id)buf[b.index] offset:0];
                }
            }
            xMetalTexture *samples[16]{};
            for (const auto &s : tpl.samples) {
                CHECK(s.buffer < 31 && args[s.buffer] && s.slot < family.samples);
                auto tex = s.dimension == air::TextureDimension::Tex1D ? luts1D[s.slot % 6] :
                           s.dimension == air::TextureDimension::Tex2D ? (s.slot & 1 ? in1 : in0) :
                           s.dimension == air::TextureDimension::Tex3D ? luts3D[s.slot % 2] : nil;
                CHECK(tex);
                samples[s.slot] = tex;
                [args[s.buffer] setTexture:(id)tex atIndex:s.index];
                [enc useResource:(id)tex usage:MTLResourceUsageRead];
            }
            for (const auto &s : tpl.storages) {
                CHECK(s.buffer < 31 && args[s.buffer] && s.slot < family.outputs);
                [args[s.buffer] setTexture:(id)outputs[s.slot] atIndex:s.index];
                [enc useResource:(id)outputs[s.slot] usage:MTLResourceUsageWrite];
            }
            cap->onWait = [&](HostChannel &h, const NativeAdrenoAbiSubmit &batch) {
                CHECK(batch.buffer_count == 1);
                const auto ib = parseIndirectIB(h, batch.buffers[0]);
                CHECK(ib.isIndirectCompute && ib.codeAddr && ib.lx == side && ib.ly == side && ib.lz == 1);
                CHECK(ib.shared == (tile ? family.outputs * 2 - 1 : 1));
                CHECK(ib.ntex == family.samples && ib.nsamp == family.samples &&
                      ib.nuav == family.buffers + family.outputs);
                auto tex = reinterpret_cast<const uint32_t *>(h.translate(ib.tableAddr, ib.ntex * 64, 1));
                auto uav = reinterpret_cast<const uint32_t *>(h.translate(ib.uavAddr, ib.nuav * 64, 1));
                for (const auto &b : tpl.buffers) {
                    const auto addr = descAddr(uav + 16 * b.slot);
                    if (tile && b.index == tpl.extentBuffer) {
                        CHECK(addr != buf[b.index].gpuAddress && uav[16 * b.slot + 2] == 1);
                        CHECK(*reinterpret_cast<const uint32_t *>(h.translate(addr, 4, 1)) == grid);
                    } else CHECK(addr == buf[b.index].gpuAddress);
                }
                for (const auto &s : tpl.samples) CHECK(descAddr(tex + 16 * s.slot) == samples[s.slot].backing->gpuAddress());
                for (const auto &s : tpl.storages)
                    CHECK(descAddr(uav + 16 * (family.buffers + s.slot)) == outputs[s.slot].backing->gpuAddress());
                ++submitted;
            };
            [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(side, side, 1)];
            [enc endEncoding];
            if (tile) std::memcpy(buf[tpl.extentBuffer].contents, &grid, sizeof(grid));
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) NSLog(@"%@ %@", name, cmd.error);
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            cap->onWait = nullptr;
            if (!tile) continue;
            const auto before = events.submissions;
            for (unsigned mode = 0; mode < 7; ++mode) @autoreleasepool {
                auto bad = [queue commandBuffer];
                auto reject = [bad computeCommandEncoder];
                [reject setComputePipelineState:pso];
                if (mode != 0) [reject setImageblockWidth:mode == 1 ? 8 : side height:side];
                for (const auto &b : tpl.buffers)
                    if (mode != 2 || b.index != tpl.extentBuffer) [reject setBuffer:buf[b.index] offset:0 atIndex:b.index];
                for (const auto &s : tpl.samples) [reject useResource:(id)samples[s.slot] usage:MTLResourceUsageRead];
                for (const auto &s : tpl.storages) [reject useResource:(id)outputs[s.slot] usage:MTLResourceUsageWrite];
                [reject dispatchThreadgroups:MTLSizeMake(mode == 6 ? 5 : 1, 1, mode == 5 ? 2 : 1)
                       threadsPerThreadgroup:MTLSizeMake(mode == 3 ? 8 : side, side, 1)];
                [reject endEncoding];
                // Late mutation to a partial group or to a grid wider than the outputs.
                const uint32_t badGrid = mode == 4 ? grid - 1 : mode == 6 ? grid + 4 * side : grid;
                std::memcpy(buf[tpl.extentBuffer].contents, &badGrid, sizeof(badGrid));
                [bad commit];
                [bad waitUntilCompleted];
                CHECK(bad.error && bad.status == MTLCommandBufferStatusError && events.submissions == before);
            }
            const uint16_t unsupported[2] = {2, 2};
            [values setConstantValue:unsupported type:MTLDataTypeUShort2 atIndex:1];
            auto other = [lib newFunctionWithName:name constantValues:values error:&error];
            CHECK(other && !error && ![device newComputePipelineStateWithFunction:other error:&error] && error);
        }
    }
    CHECK(submitted == 24);
    puts("PASS ImageIO 18 indirect loop/reduce and 6 interleaved block PSOs, PM4, immutable dimensions and 48 rejections");
    // These kernels have only sampled textures in their two argument
    // buffers. Results go to a direct storage buffer. A missing declaration
    // or a stale ID must fail before submitting the IB.
    for (NSString *kernel in @[@"xdr::compute_image_stats_8x8",@"xdr::compute_luma_gain_histogram_8x8",
                               @"xdr::compute_image_gainmap_stats_8x8"]) @autoreleasepool {
        NSError *error=nil;
        uint16_t side[2]={1,1};
        auto values=[xMetalFunctionConstantValues new];
        [values setConstantValue:side type:MTLDataTypeUShort2 atIndex:1];
        auto fn=[lib newFunctionWithName:kernel constantValues:values error:&error];
        auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
        if (error) NSLog(@"%@ %@",kernel,error);
        CHECK(pso && !error && pso.generalTemplate);
        const auto &layout=*pso.generalTemplate;
        CHECK(!layout.samples.empty() && layout.storages.empty() && layout.samples.size()<=16);
        xMetalBuffer *buf[31]{};
        for (const auto &b:layout.buffers) {
            CHECK(b.index<31);
            buf[b.index]=[device newBufferWithLength:std::max(4096u,b.minimumBytes) options:MTLResourceStorageModeShared];
            CHECK(buf[b.index]);
        }
        xMetalTexture *sample[16]{};
        for (const auto &s:layout.samples) {
            CHECK(layout.validSampleSource(s) && s.argumentBuffer<31 && s.slot<16);
            sample[s.slot]=s.dimension==air::TextureDimension::Tex2D ? in0 :
                           s.dimension==air::TextureDimension::Tex1D ? luts1D[0] : luts3D[0];
        }
        unsigned visits=0;
        cap->onWait=[&](HostChannel &h,const NativeAdrenoAbiSubmit &batch){
            CHECK(batch.buffer_count==1);
            const auto ib=parseIndirectIB(h,batch.buffers[0]);
            CHECK(ib.ntex==layout.samples.size() && ib.nuav==layout.buffers.size());
            auto tex=reinterpret_cast<const uint32_t *>(h.translate(ib.tableAddr,ib.ntex*64,1));
            for (unsigned i=0;i<ib.ntex;++i) CHECK(descAddr(tex+16*i)==sample[i].backing->gpuAddress());
            ++visits;
        };
        for (unsigned mode=0;mode<4;++mode) @autoreleasepool {
            auto cmd=mode==3 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            for (const auto &b:layout.buffers) [enc setBuffer:buf[b.index] offset:0 atIndex:b.index];
            for (const auto &s:layout.samples) {
                if (mode!=1) [enc useResource:(id)sample[s.slot] usage:MTLResourceUsageRead];
                const auto token=mode==2 ? MTLResourceID{} : sample[s.slot].gpuResourceID;
                memcpy(static_cast<uint8_t *>(buf[s.argumentBuffer].contents)+s.argumentOffset,&token,sizeof(token));
            }
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (mode==0 && cmd.error) NSLog(@"%@ %@",kernel,cmd.error);
            CHECK((cmd.status==MTLCommandBufferStatusCompleted)==(mode==0 || mode==3));
        }
        CHECK(visits==2);
        cap->onWait=nullptr;
    }
    puts("PASS ImageIO three sampled argument table kernels, six descriptor captures and six invalid bindings");
    }
    CHECK(events.waitForClose());
    CHECK(events.allocations == events.frees && !events.abandoned);
    std::puts("PASS real iOS 27 ImageIO xdr::convert_image_to_image_reduce: 6 PSOs, 24/24 arg encoders, side=1/2/4 PM4 + variant cache");
}

// ---------------------------------------------------------------------------
// 2. Synthetic multi-block tests: shared IDs, mixed formats, 1D/2D/3D,
//    late mutation, RAW/WAR on 2nd output, GPU-written arg split, unretained,
//    negatives, bounded cache eviction & thread safety.
// ---------------------------------------------------------------------------
void testSyntheticEndToEnd(const char *syntheticPath, const char *matrixPath)
{
    // A. Concurrent TimelineChannel: multi-block, mixed formats, late mutation, RAW/WAR on output 1,
    //    GPU-written arg buffer split (plus FIFO ordering with a following command buffer), unretained CB!
    {
        auto ch = std::make_unique<TimelineChannel>();
        auto *wire = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto device = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib = loadLibrary(device, syntheticPath);
        auto matrixLib = loadLibrary(device, matrixPath);
        auto queue = [device newCommandQueue];

        auto makePSO = [&](bool useAux, xMetalFunction *__strong *fnOut = nullptr) {
            auto vals = [xMetalFunctionConstantValues new];
            [vals setConstantValue:&useAux type:MTLDataTypeBool atIndex:0];
            NSError *err = nil;
            auto fn = [lib newFunctionWithName:@"indirectMultiBlock" constantValues:vals error:&err];
            CHECK(fn && !err);
            if (fnOut) *fnOut = fn;
            auto pso = [device newComputePipelineStateWithFunction:fn error:&err];
            CHECK(pso && !err && pso.isIndirectCompute);
            return pso;
        };

        xMetalFunction *fn0 = nil, *fn1 = nil;
        auto pso0 = makePSO(false, &fn0);
        auto pso1 = makePSO(true, &fn1);
        CHECK(pso0.indirectTemplate->buffers.size() == 5 &&
              pso0.indirectTemplate->samples.size() == 6 &&
              pso0.indirectTemplate->storages.size() == 2);
        CHECK(pso1.indirectTemplate->buffers.size() == 6 &&
              pso1.indirectTemplate->samples.size() == 7 &&
              pso1.indirectTemplate->storages.size() == 2);

        // Verify descriptor factory respects maxTotalThreadsPerThreadgroup / requiredThreadsPerThreadgroup.
        {
            auto desc = [MTLComputePipelineDescriptor new];
            desc.computeFunction = (id)fn0;
            desc.maxTotalThreadsPerThreadgroup = 256;
            desc.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
            NSError *err = nil;
            auto capped = [device newComputePipelineStateWithDescriptor:desc error:&err];
            CHECK(capped && !err && capped.isIndirectCompute && capped.maxTotalThreadsPerThreadgroup == 256);
        }

        // 2.1 Shared member IDs + 2 different write formats (RGBA16Float + RGBA8Unorm) + 1D/2D/3D + setBytes +
        //     mutating texture ID BEFORE commit!
        {
            auto r = makeSyntheticResources(device, fn1, true,
                                            MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
            auto out0Alt = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
            auto out1Alt = makeTex2D(device, MTLPixelFormatRGBA32Float, 16, 16, MTLTextureUsageShaderWrite);

            uint64_t seenOut0 = 0, seenOut1 = 0, seenCodeA = 0;
            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p = parseIndirectIB(h, ib);
                CHECK(p.isIndirectCompute && p.ntex == 7 && p.nuav == 8 && p.usize == 8);
                const auto *uav = reinterpret_cast<const uint32_t *>(h.translate(p.uavAddr, 8 * 64, 1));
                seenOut0 = descAddr(uav + 16 * 6);
                seenOut1 = descAddr(uav + 16 * 7);
                seenCodeA = p.codeAddr;
            };
            wire->allow(2);

            auto cmd = [queue commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            // Declare alternate textures with useResource: before dispatch!
            [enc useResource:(id)out0Alt usage:MTLResourceUsageWrite];
            [enc useResource:(id)out1Alt usage:MTLResourceUsageWrite];
            encodeSynthetic(enc, pso1, r, true, true, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [enc endEncoding];

            // Mutate BOTH output texture IDs AFTER dispatchThreadgroups and BEFORE commit!
            [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
            [r.enc3 setTexture:(id)out0Alt atIndex:1];
            [r.enc3 setTexture:(id)out1Alt atIndex:2];

            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            // Submit-time snapshot MUST observe out0Alt and out1Alt (RGBA16F + RGBA32F)!
            CHECK(seenOut0 == out0Alt.backing->gpuAddress());
            CHECK(seenOut1 == out1Alt.backing->gpuAddress());

            // Now dispatch again with original (RGBA16F + RGBA8Unorm) -> MUST compile distinct variant!
            uint64_t seenCodeB = 0;
            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p = parseIndirectIB(h, ib);
                CHECK(p.isIndirectCompute);
                seenCodeB = p.codeAddr;
            };
            [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
            [r.enc3 setTexture:(id)r.out0 atIndex:1];
            [r.enc3 setTexture:(id)r.out1 atIndex:2];
            auto cmd2 = [queue commandBuffer];
            auto enc2 = [cmd2 computeCommandEncoder];
            encodeSynthetic(enc2, pso1, r, true, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [enc2 endEncoding];
            [cmd2 commit];
            [cmd2 waitUntilCompleted];
            CHECK(!cmd2.error && cmd2.status == MTLCommandBufferStatusCompleted);
            CHECK(seenCodeB && seenCodeB != seenCodeA);
        }

        // 2.2 RAW and WAR hazards on SECOND output (b3@8, outputs[1]) vs disjoint no-split!
        {
            auto rA = makeSyntheticResources(device, fn0, false,
                                             MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float);
            auto rB = makeSyntheticResources(device, fn0, false,
                                             MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float);
            // Case 1: Disjoint outputs (sharing read-only inputs) -> single physical submission (2 IBs)!
            const auto beforeDisjoint = wire->snapshot().submissions;
            unsigned seenIBs = 0;
            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p = parseIndirectIB(h, ib);
                CHECK(p.isIndirectCompute);
                ++seenIBs;
            };
            wire->allow(1);
            auto cmdDisjoint = [queue commandBuffer];
            auto encD = [cmdDisjoint computeCommandEncoder];
            encodeSynthetic(encD, pso0, rA, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            encodeSynthetic(encD, pso0, rB, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [encD endEncoding];
            [cmdDisjoint commit];
            [cmdDisjoint waitUntilCompleted];
            CHECK(!cmdDisjoint.error && cmdDisjoint.status == MTLCommandBufferStatusCompleted);
            CHECK(wire->snapshot().submissions == beforeDisjoint + 1 && seenIBs == 2);

            // Case 2: RAW on SECOND output (rA.out1 written by Dispatch 1, sampled by Dispatch 2 as in1)!
            [rB.enc1 setArgumentBuffer:(id)rB.b1 offset:0];
            [rB.enc1 setTexture:(id)rA.out1 atIndex:1];
            [rB.enc1 setTexture:(id)rB.in2 atIndex:2];
            rB.in1 = rA.out1;
            const auto beforeRAW = wire->snapshot().submissions;
            seenIBs = 0;
            wire->allow(2);
            auto cmdRAW = [queue commandBuffer];
            auto encRAW = [cmdRAW computeCommandEncoder];
            encodeSynthetic(encRAW, pso0, rA, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            encodeSynthetic(encRAW, pso0, rB, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [encRAW endEncoding];
            [cmdRAW commit];
            [cmdRAW waitUntilCompleted];
            CHECK(!cmdRAW.error && cmdRAW.status == MTLCommandBufferStatusCompleted);
            // MUST split into 2 physical submissions with fence wait between them!
            CHECK(wire->snapshot().submissions == beforeRAW + 2 && seenIBs == 2);

            // Case 3: WAR on SECOND output (Dispatch 1 samples texX; Dispatch 2 writes texX to b3@8)!
            auto texX = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16,
                                  MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            auto rC = makeSyntheticResources(device, fn0, false,
                                             MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float);
            auto rD = makeSyntheticResources(device, fn0, false,
                                             MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float);
            [rC.enc1 setArgumentBuffer:(id)rC.b1 offset:0];
            [rC.enc1 setTexture:(id)texX atIndex:1];
            [rC.enc1 setTexture:(id)rC.in2 atIndex:2];
            rC.in1 = texX;
            [rD.enc3 setArgumentBuffer:(id)rD.b3 offset:0];
            [rD.enc3 setTexture:(id)rD.out0 atIndex:1];
            [rD.enc3 setTexture:(id)texX atIndex:2];
            rD.out1 = texX;
            const auto beforeWAR = wire->snapshot().submissions;
            seenIBs = 0;
            wire->allow(2);
            auto cmdWAR = [queue commandBuffer];
            auto encWAR = [cmdWAR computeCommandEncoder];
            encodeSynthetic(encWAR, pso0, rC, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            encodeSynthetic(encWAR, pso0, rD, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [encWAR endEncoding];
            [cmdWAR commit];
            [cmdWAR waitUntilCompleted];
            CHECK(!cmdWAR.error && cmdWAR.status == MTLCommandBufferStatusCompleted);
            CHECK(wire->snapshot().submissions == beforeWAR + 2 && seenIBs == 2);
        }

        // 2.3 GPU-written argument buffer synchronous split (concurrent TimelineChannel + FIFO ordering)!
        {
            NSError *err = nil;
            auto incPSO = [device newComputePipelineStateWithFunction:[matrixLib newFunctionWithName:@"increment"]
                                                                error:&err];
            CHECK(incPSO && !err);
            auto r = makeSyntheticResources(device, fn0, false,
                                            MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
            auto lateOut0 = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
            // Make b3 big enough for `increment` (64 * 4 = 256 bytes) AND argument buffer.
            auto gpuArgBuf = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            auto srcBuf = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            CHECK(gpuArgBuf && srcBuf);
            // Poison b3@0 with an invalid token! Only GPU Op 0 retiring writes lateOut0.gpuResourceID!
            [r.enc3 setArgumentBuffer:(id)gpuArgBuf offset:0];
            [r.enc3 setTexture:(id)r.out1 atIndex:2];
            const uint64_t poisonToken = 0xdeadbeefcafebabeULL;
            std::memcpy(gpuArgBuf.contents, &poisonToken, sizeof(poisonToken));
            r.b3 = gpuArgBuf;

            const uint64_t targetID = lateOut0.gpuResourceID._impl;
            const auto beforeSplit = wire->snapshot().submissions;
            std::vector<unsigned> order;
            uint64_t observedOut0 = 0;

            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p = parseIndirectIB(h, ib);
                if (!p.isIndirectCompute) {
                    // Op 0 (direct buffer compute `increment` writing gpuArgBuf):
                    // Simulate GPU writing the valid resource ID into gpuArgBuf!
                    order.push_back(1);
                    std::memcpy(gpuArgBuf.contents, &targetID, sizeof(targetID));
                } else {
                    order.push_back(2);
                    const auto *uav = reinterpret_cast<const uint32_t *>(h.translate(p.uavAddr, 7 * 64, 1));
                    observedOut0 = descAddr(uav + 16 * 5);
                }
            };

            // Enqueue cmd1 (which MUST split!) AND cmd2 right behind it to verify strict FIFO queue ordering!
            auto cmd1 = [queue commandBuffer];
            auto enc1 = [cmd1 computeCommandEncoder];
            [enc1 setComputePipelineState:incPSO];
            [enc1 setBuffer:srcBuf offset:0 atIndex:0];
            [enc1 setBuffer:gpuArgBuf offset:0 atIndex:1];
            [enc1 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [enc1 useResource:(id)lateOut0 usage:MTLResourceUsageWrite];
            encodeSynthetic(enc1, pso0, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [enc1 endEncoding];

            auto cmd2 = [queue commandBuffer];
            auto enc2 = [cmd2 computeCommandEncoder];
            [enc2 setComputePipelineState:incPSO];
            [enc2 setBuffer:srcBuf offset:0 atIndex:0];
            [enc2 setBuffer:srcBuf offset:0 atIndex:0];
            auto dst2 = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            [enc2 setBuffer:dst2 offset:0 atIndex:1];
            [enc2 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [enc2 endEncoding];

            // Release ONLY 1 credit first: cmd1 segment 1 must submit & retire BEFORE segment 2 or cmd2 submits!
            [cmd1 commit];
            [cmd2 commit];
            wire->await(beforeSplit + 1, 1);
            CHECK(wire->snapshot().submissions == beforeSplit + 1);
            wire->allow(1); // Retire cmd1 segment 1 (writes targetID into gpuArgBuf!)
            wire->await(beforeSplit + 2, 2);
            // Segment 2 of cmd1 MUST submit before cmd2!
            wire->allow(2); // Retire cmd1 segment 2, then cmd2!
            [cmd1 waitUntilCompleted];
            [cmd2 waitUntilCompleted];
            CHECK(!cmd1.error && cmd1.status == MTLCommandBufferStatusCompleted);
            CHECK(!cmd2.error && cmd2.status == MTLCommandBufferStatusCompleted);
            CHECK(observedOut0 == lateOut0.backing->gpuAddress());
            // Execution order MUST be: cmd1-seg1 (1), cmd1-seg2 (2), cmd2 (1)!
            CHECK(order.size() == 3 && order[0] == 1 && order[1] == 2 && order[2] == 1);
        }

        // 2.4 Unretained command buffer (both normal and GPU-written split, plus released-resource rejection)!
        {
            auto r = makeSyntheticResources(device, fn0, false,
                                            MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
            bool seen = false;
            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p = parseIndirectIB(h, ib);
                CHECK(p.isIndirectCompute && p.ntex == 6 && p.nuav == 7);
                seen = true;
            };
            wire->allow(1);
            auto cmd = [queue commandBufferWithUnretainedReferences];
            auto enc = [cmd computeCommandEncoder];
            encodeSynthetic(enc, pso0, r, false, true, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && seen);

            // Unretained CB with a dropped texture before commit -> must fail cleanly with 0 submissions!
            const auto beforeDrop = wire->snapshot().submissions;
            auto cmdDrop = [queue commandBufferWithUnretainedReferences];
            @autoreleasepool {
                auto tempOut = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
                [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
                [r.enc3 setTexture:(id)tempOut atIndex:1];
                [r.enc3 setTexture:(id)r.out1 atIndex:2];
                auto e = [cmdDrop computeCommandEncoder];
                [e useResource:(id)tempOut usage:MTLResourceUsageWrite];
                encodeSynthetic(e, pso0, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
                [e endEncoding];
            }
            [cmdDrop commit];
            [cmdDrop waitUntilCompleted];
            CHECK(cmdDrop.error && cmdDrop.status == MTLCommandBufferStatusError);
            CHECK(wire->snapshot().submissions == beforeDrop);
        }

        // The original indirect ABI still rejects mixed resources. The
        // general pipeline must keep texture(0) distinct from both tables.
        {
            NSError *err=nil;
            auto mixed=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"negativeMixedDirect"]
                                                            error:&err];
            CHECK(mixed && !err && !mixed.isIndirectCompute && mixed.generalTemplate);
            auto r=makeSyntheticResources(device,fn0,false);
            unsigned launches=0;
            wire->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
                auto p=parseIndirectIB(h,ib);
                CHECK(p.isIndirectCompute && p.ntex==2 && p.nuav==4);
                auto uav=reinterpret_cast<const uint32_t *>(h.translate(p.uavAddr,4*64,1));
                auto tex=reinterpret_cast<const uint32_t *>(h.translate(p.tableAddr,2*64,1));
                CHECK(descAddr(uav+32)==r.out1.backing->gpuAddress() &&
                      descAddr(uav+48)==r.out0.backing->gpuAddress());
                CHECK(descAddr(tex)==r.in1.backing->gpuAddress() && descAddr(tex+16)==r.in2.backing->gpuAddress());
                ++launches;
            };
            wire->allow(1);
            for (unsigned mode=0;mode<4;++mode) {
                auto before=wire->snapshot().submissions;
                auto cmd=[queue commandBuffer];
                auto enc=[cmd computeCommandEncoder];
                [enc setComputePipelineState:mixed];
                [enc setBuffer:r.b1 offset:0 atIndex:1];
                [enc setBuffer:r.b3 offset:0 atIndex:3];
                if (mode!=1) [enc setTexture:r.out1 atIndex:0];
                if (mode!=2) [enc useResource:(id)r.in1 usage:MTLResourceUsageRead];
                [enc useResource:(id)r.in2 usage:MTLResourceUsageRead];
                if (mode!=3) [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status==(mode ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted));
                CHECK(wire->snapshot().submissions==before+unsigned(mode==0) && launches==1);
            }
            wire->inspect={};
            puts("PASS mixed texture(0) and two argument buffers, two output formats and three missing bindings");
        }

        // 2.5 Negative tests: ALL must fail cleanly with ZERO GPU submissions!
        {
            // Negative kernels rejected at PSO creation or dispatch without submitting:
            {
                NSError *err = nil;
                // read_write remains outside the legacy indirect ABI. The general
                // path now resolves a bounded image with explicit read and write access.
                auto state=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"negativeReadWriteArg"]
                                                                 error:&err];
                CHECK(state && !err && !state.isIndirectCompute && state.generalTemplate);
                const auto &slots=state.generalTemplate->storages;
                CHECK(slots.size()==1 && slots[0].argumentBuffer==3 && !slots[0].argumentOffset &&
                      slots[0].read && slots[0].write);
            }
            // Negative kernels that pass template inspect (non-zero mip, dynamic write) must fail cleanly at variant
            // compile with ZERO GPU submissions!
            for (NSString *badName in @[@"negativeNonZeroMip", @"negativeDynamicWrite"]) {
                NSError *err = nil;
                auto badFn = [lib newFunctionWithName:badName];
                CHECK(badFn);
                auto badPSO = [device newComputePipelineStateWithFunction:badFn error:&err];
                if (badPSO) {
                    auto e3 = [badFn newArgumentEncoderWithBufferIndex:3];
                    auto b3 = [device newBufferWithLength:e3.encodedLength options:MTLResourceStorageModeShared];
                    auto o0 = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
                    auto o1 = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
                    [e3 setArgumentBuffer:(id)b3 offset:0];
                    [e3 setTexture:(id)o0 atIndex:1];
                    [e3 setTexture:(id)o1 atIndex:2];
                    auto b15 = [device newBufferWithLength:16 options:MTLResourceStorageModeShared];
                    const auto before = wire->snapshot().submissions;
                    auto cmd = [queue commandBuffer];
                    auto enc = [cmd computeCommandEncoder];
                    [enc setComputePipelineState:badPSO];
                    [enc setBuffer:b3 offset:0 atIndex:3];
                    if ([badName isEqualToString:@"negativeDynamicWrite"])
                        [enc setBuffer:b15 offset:0 atIndex:15];
                    [enc useResource:(id)o0 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)o1 usage:MTLResourceUsageWrite];
                    [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError);
                    CHECK(wire->snapshot().submissions == before);
                }
            }

            // Peer device for wrong-device negative test
            Events peerEvents;
            @autoreleasepool {
            std::shared_ptr<Session> peerSession;
            CHECK(!Session::open(std::make_unique<HostChannel>(peerEvents), peerSession));
            auto peerDevice = [[xMetalDevice alloc] initWithSession:std::move(peerSession)];
            auto foreignTex = makeTex2D(peerDevice, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderRead);

            enum NegCase {
                MissingUseRead,
                MissingUseWrite,
                WrongUsageReadOnlyForStorage,
                WrongUsageWriteOnlyForSample,
                WrongDeviceUseResource,
                WrongDeviceInArgBuf,
                MemorylessTexture,
                WriteWriteAlias,
                WriteWriteViewAlias,
                WriteReadAlias,
                WriteBufferAlias,
                WrongDim2DIn1D,
                WrongDim2DIn3D,
                NonWholeDispatchThreads,
                GroupsOver65535,
                InvalidWriteFormatR16Uint,
                ExpiredTextureID,
                NegCount
            };

            for (int c = 0; c < NegCount; ++c) @autoreleasepool {
                auto r = makeSyntheticResources(device, fn0, false,
                                                MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
                const auto before = wire->snapshot().submissions;
                auto cmd = [queue commandBuffer];
                auto enc = [cmd computeCommandEncoder];
                [enc setComputePipelineState:pso0];
                [enc setBuffer:r.b1 offset:0 atIndex:1];
                [enc setBuffer:r.b3 offset:0 atIndex:3];
                [enc setBuffer:r.b6 offset:0 atIndex:6];
                [enc setBuffer:r.b8 offset:0 atIndex:8];
                [enc setBuffer:r.b15 offset:0 atIndex:15];

                id<MTLResource> __unsafe_unretained reads[6] = {
                    (id)r.in1, (id)r.in2, (id)r.lut0_1d, (id)r.lut0_3d, (id)r.lut1_1d, (id)r.lut1_3d
                };
                id<MTLResource> __unsafe_unretained writes[2] = {(id)r.out0, (id)r.out1};

                MTLSize groups = MTLSizeMake(1, 16, 1);
                MTLSize threads = MTLSizeMake(16, 1, 1);
                bool useDispatchThreads = false;
                MTLSize grid = MTLSizeMake(16, 16, 1);

                switch (c) {
                case MissingUseRead:
                    [enc useResources:reads + 1 count:5 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                case MissingUseWrite:
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                    break;
                case WrongUsageReadOnlyForStorage:
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)r.out1 usage:MTLResourceUsageRead];
                    break;
                case WrongUsageWriteOnlyForSample:
                    [enc useResources:reads + 1 count:5 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.in1 usage:MTLResourceUsageWrite];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                case WrongDeviceUseResource:
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)foreignTex usage:MTLResourceUsageRead];
                    break;
                case WrongDeviceInArgBuf: {
                    const uint64_t foreignID = foreignTex.gpuResourceID._impl;
                    std::memcpy(r.b1.contents, &foreignID, sizeof(foreignID));
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                }
                case MemorylessTexture: {
                    auto mem = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16,
                                         MTLTextureUsageRenderTarget, MTLStorageModeMemoryless);
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)mem usage:MTLResourceUsageRead];
                    break;
                }
                case WriteWriteAlias:
                    [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
                    [r.enc3 setTexture:(id)r.out0 atIndex:1];
                    [r.enc3 setTexture:(id)r.out0 atIndex:2];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                    break;
                case WriteWriteViewAlias: {
                    auto view = [r.out0 newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float];
                    CHECK(view && view != r.out0 && view.backing == r.out0.backing);
                    [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
                    [r.enc3 setTexture:(id)r.out0 atIndex:1];
                    [r.enc3 setTexture:(id)view atIndex:2];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)view usage:MTLResourceUsageWrite];
                    break;
                }
                case WriteReadAlias:
                    [r.enc1 setArgumentBuffer:(id)r.b1 offset:0];
                    [r.enc1 setTexture:(id)r.out0 atIndex:1];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageRead | MTLResourceUsageWrite];
                    [enc useResource:(id)r.out1 usage:MTLResourceUsageWrite];
                    break;
                case WriteBufferAlias: {
                    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                 width:16 height:16 mipmapped:NO];
                    td.storageMode = MTLStorageModeShared;
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
                    const NSUInteger pitch = 64;
                    auto sharedBuf = [device newBufferWithLength:pitch * 16 options:MTLResourceStorageModeShared];
                    auto bufTex = [sharedBuf newTextureWithDescriptor:td offset:0 bytesPerRow:pitch];
                    CHECK(sharedBuf && bufTex && bufTex.backing == sharedBuf.backing);
                    [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
                    [r.enc3 setTexture:(id)r.out0 atIndex:1];
                    [r.enc3 setTexture:(id)bufTex atIndex:2];
                    [enc setBuffer:sharedBuf offset:0 atIndex:15];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)r.out0 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)bufTex usage:MTLResourceUsageWrite];
                    break;
                }
                case WrongDim2DIn1D:
                    [r.enc6 setArgumentBuffer:(id)r.b6 offset:0];
                    [r.enc6 setTexture:(id)r.in1 atIndex:7];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                case WrongDim2DIn3D:
                    [r.enc6 setArgumentBuffer:(id)r.b6 offset:0];
                    [r.enc6 setTexture:(id)r.in1 atIndex:9];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                case NonWholeDispatchThreads:
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    useDispatchThreads = true;
                    grid = MTLSizeMake(17, 16, 1);
                    break;
                case GroupsOver65535:
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    groups = MTLSizeMake(65536, 1, 1);
                    break;
                case InvalidWriteFormatR16Uint: {
                    auto u16 = makeTex2D(device, MTLPixelFormatR16Uint, 16, 16, MTLTextureUsageShaderWrite);
                    [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
                    [r.enc3 setTexture:(id)u16 atIndex:1];
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResource:(id)u16 usage:MTLResourceUsageWrite];
                    [enc useResource:(id)r.out1 usage:MTLResourceUsageWrite];
                    break;
                }
                case ExpiredTextureID: {
                    uint64_t deadID = 0;
                    @autoreleasepool {
                        auto temp = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
                        deadID = temp.gpuResourceID._impl;
                    }
                    std::memcpy(r.b3.contents, &deadID, sizeof(deadID));
                    [enc useResources:reads count:6 usage:MTLResourceUsageRead];
                    [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
                    break;
                }
                }

                if (useDispatchThreads)
                    [enc dispatchThreads:grid threadsPerThreadgroup:threads];
                else
                    [enc dispatchThreadgroups:groups threadsPerThreadgroup:threads];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError);
                CHECK(wire->snapshot().submissions == before);
            }
            }
            CHECK(peerEvents.waitForClose());
        }

        // 2.6 Bounded IndirectVariantCache (>32 variants evict cleanly) + concurrent thread-safety (TSan)!
        {
            auto r = makeSyntheticResources(device, fn0, false,
                                            MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
            wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
                CHECK(parseIndirectIB(h, ib).isIndirectCompute);
            };
            // Compile 36 distinct localSize variants across 2 concurrent threads to verify both
            // thread-safety under TSan and bounded eviction at maxVariants == 32!
            auto q2 = [device newCommandQueue];
            wire->allow(36);
            auto runRange = [&](xMetalCommandQueue *q, unsigned start, unsigned end) {
                for (unsigned w = start; w < end; ++w) @autoreleasepool {
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd computeCommandEncoder];
                    encodeSynthetic(enc, pso0, r, false, false,
                                    MTLSizeMake(1, 1, 1), MTLSizeMake(w, 1, 1));
                    [enc endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
                }
            };
            std::thread t1(runRange, queue, 1u, 19u);
            std::thread t2(runRange, q2, 19u, 37u);
            t1.join();
            t2.join();
            BorrowedResources::Programs pinned;
            CHECK([pso0 pinPrograms:pinned] && pinned.size() == IndirectVariantCache::maxVariants);
        }
        wire->inspect = nullptr;
    }

    // B. Serial HostChannel: verify GPU-written argument buffer split works on serial transport too!
    {
        Events serialEvents;
        @autoreleasepool {
        auto ch = std::make_unique<SerialInspectChannel>(serialEvents);
        auto *cap = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto device = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib = loadLibrary(device, syntheticPath);
        auto matrixLib = loadLibrary(device, matrixPath);
        auto queue = [device newCommandQueue];

        bool useAux = false;
        auto vals = [xMetalFunctionConstantValues new];
        [vals setConstantValue:&useAux type:MTLDataTypeBool atIndex:0];
        NSError *err = nil;
        auto fn = [lib newFunctionWithName:@"indirectMultiBlock" constantValues:vals error:&err];
        auto pso = [device newComputePipelineStateWithFunction:fn error:&err];
        auto incPSO = [device newComputePipelineStateWithFunction:[matrixLib newFunctionWithName:@"increment"]
                                                            error:&err];
        CHECK(fn && pso && incPSO && !err);

        auto r = makeSyntheticResources(device, fn, false,
                                        MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm);
        auto lateOut = makeTex2D(device, MTLPixelFormatRGBA16Float, 16, 16, MTLTextureUsageShaderWrite);
        auto gpuArgBuf = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto srcBuf = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        [r.enc3 setArgumentBuffer:(id)gpuArgBuf offset:0];
        [r.enc3 setTexture:(id)r.out1 atIndex:2];
        const uint64_t bad = 0x1122334455667788ULL;
        std::memcpy(gpuArgBuf.contents, &bad, sizeof(bad));
        r.b3 = gpuArgBuf;

        const uint64_t goodID = lateOut.gpuResourceID._impl;
        uint64_t seenOut0 = 0;
        unsigned waits = 0;
        cap->onWait = [&](HostChannel &h, const NativeAdrenoAbiSubmit &batch) {
            CHECK(batch.buffer_count == 1);
            auto p = parseIndirectIB(h, batch.buffers[0]);
            ++waits;
            if (!p.isIndirectCompute) {
                std::memcpy(gpuArgBuf.contents, &goodID, sizeof(goodID));
            } else {
                const auto *uav = reinterpret_cast<const uint32_t *>(h.translate(p.uavAddr, 7 * 64, 1));
                seenOut0 = descAddr(uav + 16 * 5);
            }
        };

        auto cmd = [queue commandBuffer];
        auto enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:incPSO];
        [enc setBuffer:srcBuf offset:0 atIndex:0];
        [enc setBuffer:gpuArgBuf offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc useResource:(id)lateOut usage:MTLResourceUsageWrite];
        encodeSynthetic(enc, pso, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
        CHECK(waits == 2 && seenOut0 == lateOut.backing->gpuAddress());
        cap->onWait = nullptr;
        }
        CHECK(serialEvents.waitForClose());
        CHECK(serialEvents.allocations == serialEvents.frees && !serialEvents.abandoned);
    }

    // C. Verify staged no-copy surface writeback for BOTH outputs (and failure when second output sync fails)!
    {
        auto ch = std::make_unique<ImportChannel>();
        ch->failImport = true; // Force staged no-copy buffers for both outputs!
        auto *wire = &ch->timeline;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto device = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto lib = loadLibrary(device, syntheticPath);
        auto queue = [device newCommandQueue];

        bool useAux = false;
        auto vals = [xMetalFunctionConstantValues new];
        [vals setConstantValue:&useAux type:MTLDataTypeBool atIndex:0];
        NSError *err = nil;
        auto fn = [lib newFunctionWithName:@"indirectMultiBlock" constantValues:vals error:&err];
        auto pso = [device newComputePipelineStateWithFunction:fn error:&err];
        CHECK(fn && pso && !err);

        auto r = makeSyntheticResources(device, fn, false,
                                        MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm);
        // Create two page-aligned staged no-copy buffers wrapped as whole-buffer writable 2D textures.
        const size_t page = size_t(getpagesize());
        constexpr NSUInteger side = 16, pitch = 64, bytes = pitch * side;
        void *mem0 = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        void *mem1 = mmap(nullptr, page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK(mem0 != MAP_FAILED && mem1 != MAP_FAILED);
        std::memset(mem0, 0x11, page);
        std::memset(mem1, 0x22, page);
        auto buf0 = [device newBufferWithBytesNoCopy:mem0 length:bytes options:MTLResourceStorageModeShared deallocator:nil];
        auto buf1 = [device newBufferWithBytesNoCopy:mem1 length:bytes options:MTLResourceStorageModeShared deallocator:nil];
        CHECK(buf0 && buf1);
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                     width:side height:side mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        auto stOut0 = [buf0 newTextureWithDescriptor:td offset:0 bytesPerRow:pitch];
        auto stOut1 = [buf1 newTextureWithDescriptor:td offset:0 bytesPerRow:pitch];
        CHECK(stOut0 && stOut1);
        [r.enc3 setArgumentBuffer:(id)r.b3 offset:0];
        [r.enc3 setTexture:(id)stOut0 atIndex:1];
        [r.enc3 setTexture:(id)stOut1 atIndex:2];
        r.out0 = stOut0;
        r.out1 = stOut1;

        wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
            auto p = parseIndirectIB(h, ib);
            CHECK(p.isIndirectCompute);
            const auto *uav = reinterpret_cast<const uint32_t *>(h.translate(p.uavAddr, 7 * 64, 1));
            // Simulate GPU writing distinct sentinel patterns into BOTH staged output BOs!
            std::memset(h.translate(descAddr(uav + 16 * 5), bytes, 3), 0xA1, bytes);
            std::memset(h.translate(descAddr(uav + 16 * 6), bytes, 3), 0xB2, bytes);
        };
        wire->allow(1);
        auto cmd = [queue commandBuffer];
        auto enc = [cmd computeCommandEncoder];
        encodeSynthetic(enc, pso, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
        // BOTH staged outputs MUST have been synchronized back to caller memory!
        CHECK(static_cast<const uint8_t *>(mem0)[0] == 0xA1 && static_cast<const uint8_t *>(mem0)[bytes - 1] == 0xA1);
        CHECK(static_cast<const uint8_t *>(mem1)[0] == 0xB2 && static_cast<const uint8_t *>(mem1)[bytes - 1] == 0xB2);

        // Pre-submit read-only on SECOND output must reject without submitting!
        CHECK(!mprotect(mem1, page, PROT_READ));
        const auto beforeRo = wire->snapshot().submissions;
        auto cmdRo = [queue commandBuffer];
        auto encRo = [cmdRo computeCommandEncoder];
        encodeSynthetic(encRo, pso, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
        [encRo endEncoding];
        [cmdRo commit];
        [cmdRo waitUntilCompleted];
        CHECK(cmdRo.error && cmdRo.status == MTLCommandBufferStatusError);
        CHECK(wire->snapshot().submissions == beforeRo);
        CHECK(!mprotect(mem1, page, PROT_READ | PROT_WRITE));

        // Post-retire writeback failure on SECOND output must fail the ENTIRE batch!
        wire->inspect = [&](HostChannel &h, const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(parseIndirectIB(h, ib).isIndirectCompute);
            CHECK(!mprotect(mem1, page, PROT_READ));
        };
        wire->allow(1);
        auto cmdFailWb = [queue commandBuffer];
        auto encFailWb = [cmdFailWb computeCommandEncoder];
        encodeSynthetic(encFailWb, pso, r, false, false, MTLSizeMake(1, 16, 1), MTLSizeMake(16, 1, 1));
        [encFailWb endEncoding];
        [cmdFailWb commit];
        [cmdFailWb waitUntilCompleted];
        CHECK(cmdFailWb.error && cmdFailWb.status == MTLCommandBufferStatusError);
        CHECK(!mprotect(mem1, page, PROT_READ | PROT_WRITE));

        // Release wrappers before unmapping caller memory.
        stOut0 = nil; stOut1 = nil; buf0 = nil; buf1 = nil;
        r.out0 = nil; r.out1 = nil;
        wire->inspect = nullptr;
        CHECK(!munmap(mem0, page) && !munmap(mem1, page));
    }

    std::puts("PASS synthetic indirect compute: shared IDs, mixed write formats, 1D/2D/3D LUTs, late mutation, "
              "RAW/WAR on 2nd output, serial+concurrent GPU-arg split, unretained CB, 17+ negatives, "
              "staged dual-output sync, bounded cache + TSan");
}

// ---------------------------------------------------------------------------
// 3. Apple GPU reference pixel comparison on BOTH outputs (RGBA16Float + RGBA8Unorm)
// ---------------------------------------------------------------------------
void testAppleReference(const char *macosxMetallibPath)
{
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    CHECK(d);
    NSError *err = nil;
    auto url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:macosxMetallibPath]];
    auto lib = [d newLibraryWithURL:url error:&err];
    CHECK(lib && !err);
    auto queue = [d newCommandQueue];
    CHECK(queue);

    for (bool useAux : {false, true}) @autoreleasepool {
        auto vals = [MTLFunctionConstantValues new];
        [vals setConstantValue:&useAux type:MTLDataTypeBool atIndex:0];
        auto fn = [lib newFunctionWithName:@"indirectMultiBlock" constantValues:vals error:&err];
        CHECK(fn && !err);
        auto pso = [d newComputePipelineStateWithFunction:fn error:&err];
        CHECK(pso && !err);

        auto e1 = [fn newArgumentEncoderWithBufferIndex:1];
        auto e3 = [fn newArgumentEncoderWithBufferIndex:3];
        auto e6 = [fn newArgumentEncoderWithBufferIndex:6];
        auto e8 = [fn newArgumentEncoderWithBufferIndex:8];
        auto e9 = useAux ? [fn newArgumentEncoderWithBufferIndex:9] : nil;
        auto b1 = [d newBufferWithLength:e1.encodedLength options:MTLResourceStorageModeShared];
        auto b3 = [d newBufferWithLength:e3.encodedLength options:MTLResourceStorageModeShared];
        auto b6 = [d newBufferWithLength:e6.encodedLength options:MTLResourceStorageModeShared];
        auto b8 = [d newBufferWithLength:e8.encodedLength options:MTLResourceStorageModeShared];
        auto b9 = useAux ? [d newBufferWithLength:e9.encodedLength options:MTLResourceStorageModeShared] : nil;

        auto mk2d = [&](MTLPixelFormat fmt, MTLTextureUsage usage) {
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:4 height:4 mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = usage;
            return [d newTextureWithDescriptor:td];
        };
        auto mk1d = [&]() {
            auto td = [MTLTextureDescriptor new];
            td.textureType = MTLTextureType1D;
            td.pixelFormat = MTLPixelFormatRGBA16Float;
            td.width = 4; td.height = 1; td.depth = 1; td.mipmapLevelCount = 1;
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            return [d newTextureWithDescriptor:td];
        };
        auto mk3d = [&]() {
            auto td = [MTLTextureDescriptor new];
            td.textureType = MTLTextureType3D;
            td.pixelFormat = MTLPixelFormatRGBA16Float;
            td.width = 4; td.height = 4; td.depth = 4; td.mipmapLevelCount = 1;
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            return [d newTextureWithDescriptor:td];
        };

        auto in1 = mk2d(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
        auto in2 = mk2d(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
        auto inExtra = useAux ? mk2d(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead) : nil;
        auto lut0_1d = mk1d(), lut1_1d = mk1d();
        auto lut0_3d = mk3d(), lut1_3d = mk3d();
        auto out0 = mk2d(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderWrite);
        auto out1 = mk2d(MTLPixelFormatRGBA8Unorm, MTLTextureUsageShaderWrite);

        std::vector<__fp16> p1(16 * 4), p2(16 * 4), pExtra(16 * 4);
        for (unsigned y = 0; y < 4; ++y) {
            for (unsigned x = 0; x < 4; ++x) {
                const unsigned idx = (y * 4 + x) * 4;
                p1[idx + 0] = __fp16(0.125f + 0.0625f * x);
                p1[idx + 1] = __fp16(0.25f + 0.0625f * y);
                p1[idx + 2] = __fp16(0.0625f * (x + y));
                p1[idx + 3] = __fp16(0.5f);
                p2[idx + 0] = __fp16(0.2f + 0.05f * y);
                p2[idx + 1] = __fp16(0.3f + 0.05f * x);
                p2[idx + 2] = __fp16(0.1f + 0.025f * (x + y));
                p2[idx + 3] = __fp16(0.375f);
                pExtra[idx + 0] = __fp16(0.0625f);
                pExtra[idx + 1] = __fp16(0.125f);
                pExtra[idx + 2] = __fp16(0.03125f);
                pExtra[idx + 3] = __fp16(0.25f);
            }
        }
        [in1 replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:p1.data() bytesPerRow:4 * 8];
        [in2 replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:p2.data() bytesPerRow:4 * 8];
        if (useAux)
            [inExtra replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:pExtra.data() bytesPerRow:4 * 8];

        // Fill constant LUT values so 1D -> 3D lookup is exact and independent of filter rounding.
        const __fp16 curve0[4] = {0.5f, 0.5f, 0.5f, 1.0f};
        const __fp16 curve1[4] = {0.25f, 0.25f, 0.25f, 1.0f};
        const __fp16 cube0Val[4] = {0.25f, 0.125f, 0.0625f, 0.25f};
        const __fp16 cube1Val[4] = {0.125f, 0.25f, 0.1875f, 0.25f};
        std::vector<__fp16> c0(4 * 4), c1(4 * 4), v0(64 * 4), v1(64 * 4);
        for (unsigned i = 0; i < 4; ++i) {
            std::memcpy(&c0[i * 4], curve0, sizeof(curve0));
            std::memcpy(&c1[i * 4], curve1, sizeof(curve1));
        }
        for (unsigned i = 0; i < 64; ++i) {
            std::memcpy(&v0[i * 4], cube0Val, sizeof(cube0Val));
            std::memcpy(&v1[i * 4], cube1Val, sizeof(cube1Val));
        }
        [lut0_1d replaceRegion:MTLRegionMake1D(0, 4) mipmapLevel:0 withBytes:c0.data() bytesPerRow:4 * 8];
        [lut1_1d replaceRegion:MTLRegionMake1D(0, 4) mipmapLevel:0 withBytes:c1.data() bytesPerRow:4 * 8];
        [lut0_3d replaceRegion:MTLRegionMake3D(0, 0, 0, 4, 4, 4) mipmapLevel:0 slice:0
                     withBytes:v0.data() bytesPerRow:4 * 8 bytesPerImage:16 * 8];
        [lut1_3d replaceRegion:MTLRegionMake3D(0, 0, 0, 4, 4, 4) mipmapLevel:0 slice:0
                     withBytes:v1.data() bytesPerRow:4 * 8 bytesPerImage:16 * 8];

        [e1 setArgumentBuffer:(id)b1 offset:0];
        [e1 setTexture:in1 atIndex:1];
        [e1 setTexture:in2 atIndex:2];
        *static_cast<uint8_t *>([e1 constantDataAtIndex:3]) = 1;
        *static_cast<uint16_t *>([e1 constantDataAtIndex:4]) = 64;
        *static_cast<uint8_t *>([e1 constantDataAtIndex:5]) = 0;
        [e3 setArgumentBuffer:(id)b3 offset:0];
        [e3 setTexture:out0 atIndex:1];
        [e3 setTexture:out1 atIndex:2];
        [e6 setArgumentBuffer:(id)b6 offset:0];
        [e6 setTexture:lut0_1d atIndex:7];
        [e6 setTexture:lut0_3d atIndex:9];
        [e8 setArgumentBuffer:(id)b8 offset:0];
        [e8 setTexture:lut1_1d atIndex:7];
        [e8 setTexture:lut1_3d atIndex:9];
        if (useAux) {
            [e9 setArgumentBuffer:(id)b9 offset:0];
            [e9 setTexture:inExtra atIndex:1];
        }

        struct SmallParams { uint8_t tag; uint8_t pad; uint16_t bias; } params{0, 0, 64};
        auto cmd = [queue commandBuffer];
        auto enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:pso];
        [enc setBuffer:b1 offset:0 atIndex:1];
        [enc setBuffer:b3 offset:0 atIndex:3];
        [enc setBuffer:b6 offset:0 atIndex:6];
        [enc setBuffer:b8 offset:0 atIndex:8];
        if (useAux) [enc setBuffer:b9 offset:0 atIndex:9];
        [enc setBytes:&params length:sizeof(params) atIndex:15];
        id<MTLResource> __unsafe_unretained reads[7] = {in1, in2, lut0_1d, lut0_3d, lut1_1d, lut1_3d, inExtra};
        [enc useResources:reads count:(useAux ? 7 : 6) usage:MTLResourceUsageRead];
        id<MTLResource> __unsafe_unretained writes[2] = {out0, out1};
        [enc useResources:writes count:2 usage:MTLResourceUsageWrite];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);

        std::vector<__fp16> got0(16 * 4);
        std::vector<uint8_t> got1(16 * 4);
        [out0 getBytes:got0.data() bytesPerRow:4 * 8 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
        [out1 getBytes:got1.data() bytesPerRow:4 * 4 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];

        const float gain = 1.5f; // (64 + 64) / 256.0 + (1 + 0)
        for (unsigned i = 0; i < 16; ++i) {
            for (unsigned c = 0; c < 4; ++c) {
                const float a = float(p1[i * 4 + c]) + (useAux ? float(pExtra[i * 4 + c]) : 0.0f);
                const float b = float(p2[i * 4 + c]);
                const float exp0 = a * gain + float(cube0Val[c]);
                const float exp1 = std::clamp(b + float(cube1Val[c]), 0.0f, 1.0f);
                CHECK(std::fabs(float(got0[i * 4 + c]) - exp0) <= 0.004f);
                const int expByte = int(std::lround(exp1 * 255.0f));
                CHECK(std::abs(int(got1[i * 4 + c]) - expByte) <= 1);
            }
        }
    }
    std::puts("PASS Apple GPU reference pixel verification on both outputs (RGBA16Float + RGBA8Unorm, kUseAux=0/1)");
}
} // namespace

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc == 3 && std::strcmp(argv[1], "--apple") == 0) {
            testAppleReference(argv[2]);
            return 0;
        }
        CHECK(argc >= 3 && argc <= 5);
        testSyntheticEndToEnd(argv[1], argv[2]);
        if (argc >= 4 && argv[3][0]) testRealImageIO(argv[3]);
        if (argc == 5) testSparseCoreImage(argv[4]);
    }
    return 0;
}
