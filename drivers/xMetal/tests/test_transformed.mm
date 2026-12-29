// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#include "../NativeAdrenoFlexABI.hpp"
#import "../xMetalIOSurface.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "../NativeRenderStream.hpp"
#include "../NativeTransformed.hpp"
#include "HostChannel.hpp"
#include "PrivateSample.hpp"
#include "system_surface_fixture.hpp"
#include <algorithm>
#include <array>
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalRenderPipelineState (DirectTesting)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end
@interface xMetalLibrary (DirectTesting)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr uint32_t matrixMarker = 0x3f8103a5, boundsMarker = 0x3e812de1, vertexMarker = 0x3e8ab135;
struct Inspect final : Channel {
    HostChannel host;
    PrivateSample image;
    xmetal::a8xx::ImageView linear{};
    unsigned mip = 0;
    unsigned stride = 40;
    uint64_t vertex = 0, fragment = 0;
    std::unique_ptr<xmetal::air::Shader> compiled[2];
    unsigned targets[2]{}, source = 0, vertices = 0, expected = 0;
    uint64_t imported = 0;
    bool immediate = false, blitSuffix = false;
    explicit Inspect(Events &events) : host(events)
    {
        host.device.va_size = 64u << 20;
        host.params.max_bo_bytes = 16u << 20;
        host.params.flags |= NativeAdrenoParamsImportRwCoherent;
        host.allowBatch = true;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { CHECK(!imported); return host.close(); }
    void verifyWords(const uint32_t *p, const uint32_t *end, unsigned index)
    {
        CHECK((index == 0 ? end - p > 600 : end - p > 120) && end - p <= 1024);
        const auto *body = p + sm8850gpu::context::prefixWords;
        CHECK(body < end);
        auto findReg = [&](uint32_t a, uint32_t n) -> const uint32_t * {
            const auto prefix = 0x40000000u | (uint32_t(!__builtin_parity(a)) << 27) |
                                (a << 8) | (uint32_t(!__builtin_parity(n)) << 7) | n;
            auto it = std::find(body, end, prefix);
            if (it == end || end - it <= n) return nullptr;
            return it + 1;
        };
        auto reg = [&](uint32_t a, uint32_t n) {
            auto *found = findReg(a, n);
            CHECK(found);
            return found;
        };
        auto va = [](const uint32_t *w) { return w[0] | uint64_t(w[1]) << 32; };
        auto program = [&](uint32_t r) -> uint64_t {
            auto *w = findReg(r, 3);
            if (!w) {
                CHECK(index > 0);
                return r == 0xa81b ? vertex : fragment;
            }
            const auto addr = va(w + 1);
            for (auto &[handle,b] : host.bos) if (b.va == addr) {
                CHECK(handle && b.permissions == 1 && !b.leased && !b.mapped && b.data);
                const auto &image = compiled[r == 0xa81b ? 0 : 1]->binary();
                CHECK(image.code && image.code_bytes && image.code_bytes <= b.bytes);
                CHECK(!std::memcmp(b.data, image.code, image.code_bytes));
                return addr;
            }
            std::abort();
        };
        const auto vs = program(0xa81b), fs = program(0xa982);
        if (!vertex) { vertex = vs; fragment = fs; }
        CHECK(vs == vertex && fs == fragment && vs != fs);
        for (unsigned i = 0; i < 2; ++i) {
            auto *rt = reg(0x8820 + 8*i, 8);
            CHECK(va(rt+5) == host.bo(targets[i]).va && rt[2] == (48u | ((1-i)<<13)));
        }
        CHECK(va(reg(0x8830, 8)+5) == 0);
        const auto desc = va(reg(0xa9e4, 2)), vbo = va(reg(0xa010, 4));
        CHECK(va(reg(0xa9e0, 2)) == desc + 64 && reg(0xa010, 4)[3] == stride);
        const auto *table = reinterpret_cast<const uint32_t *>(host.translate(desc, 80, 1));
        CHECK(table && table[16]);
        if (image.source) {
            CHECK(image.source == source && !host.bo(source).mapped && !host.bo(source).leased);
            CHECK(!std::memcmp(table,image.view.sampled.data(),64));
        } else if (linear.pixels) {
            if (mip) {
                const unsigned cpp = mip == 3 ? 8 : 4;
                CHECK(linear.pixels == host.bo(source).va + cpp * (320*129 + 192*64));
                CHECK((table[6] & 0xffffffu) == 128*cpp*8 && (table[6] >> 28) == 2);
                CHECK((table[7] & 0x7fffffu) == (59904*cpp + 4095)/4096);
                CHECK((table[16] & 3) == unsigned(mip > 1));
                CHECK((table[17] & 0xffffffu) == (mip==1 ? 512u : mip==2 ? (64u<<12)|384u : (128u<<12)|256u));
                CHECK(table[16] >> 29 == (mip == 3 ? 3u : 0u));
            } else CHECK(linear.pixels==host.bo(source).va+4096);
            CHECK(!std::memcmp(table,linear.sampled.data(),64));
        } else CHECK(table[0] == uint32_t(host.bo(source).va));
        if (immediate) {
            const auto *snapshot = reinterpret_cast<const uint32_t *>(host.translate(vbo, 160, 1));
            CHECK(snapshot && snapshot[0] == vertexMarker && vbo != host.bo(vertices).va);
        } else CHECK(vbo == host.bo(vertices).va + 16);
        CHECK(std::count(p, end, matrixMarker) == 1);
        CHECK(std::count(p, end, boundsMarker + index) == 1);
    }
    void verify(const NativeAdrenoAbiSubmitBuffer &cmd)
    {
        const auto &ib = host.bo(cmd.handle);
        CHECK(ib.permissions == 1 && ib.mapped && ib.leased && cmd.bytes <= ib.bytes);
        const auto *p = static_cast<const uint32_t *>(ib.data), *end = p + cmd.bytes / 4;
        if (expected == 1) {
            CHECK(ib.bytes == 4096);
            return verifyWords(p,end,0);
        }
        // One root and a contiguous draw stream. Decode only packet headers,
        // including shader constants whose payload can look like a header.
        CHECK(cmd.bytes > 40 && cmd.bytes <= 4096);
        const auto *jump = end - 9;
        CHECK(jump[0] == 0x70bf8003 && jump[3] && jump[3] <= 0xfffff);
        CHECK((jump[1] | uint64_t(jump[2]) << 32) == ib.va + 4096);
        CHECK(4096 + jump[3] * 4ull <= ib.bytes);
        const auto *start = p + 1024, *stop = start + jump[3];
        unsigned verified = 0;
        for (auto *cursor = start; cursor < stop;) {
            const auto header = *cursor;
            const uint32_t type = header >> 28;
            CHECK(type == 4 || type == 7);
            uint32_t n = header & (type == 4 ? 0x7f : 0x3fff);
            CHECK(stop - cursor > n);
            cursor += n + 1;
            if (type != 7) continue;
            const auto op = (header >> 16) & 0x7f;
            CHECK(op != 0x26 && op != 0x3f && op != 0x46);
            if (op != 0x38) continue;
            CHECK(n == 3 && verified < expected);
            std::array<uint32_t,1024> draw{};
            CHECK((jump - p) + (cursor - start) + 6 <= 1024);
            auto *dst = std::copy(p, jump, draw.data());
            dst = std::copy(start, cursor, dst);
            dst = std::copy(jump + 4, end, dst);
            verifyWords(draw.data(), dst, verified++);
            start = cursor;
        }
        CHECK(verified == expected && start == stop);
    }
    void verifyMips(const NativeAdrenoAbiSubmitBuffer &cmd)
    {
        auto &bo = host.bo(cmd.handle);
        CHECK(bo.mapped && bo.leased && bo.permissions == 1 && cmd.bytes <= bo.bytes);
        auto *p = static_cast<const uint32_t *>(bo.data);
        auto *end = p + cmd.bytes/4;
        const unsigned cpp = mip == 3 ? 8 : 4;
        uint64_t base = linear.pixels;
        unsigned step = 0, clean = 0, dirty = 0;
        bool src = false, dst = false, coords = false;
        while (p < end) {
            const auto h = *p++, type = h >> 28;
            const auto n = h & (type == 4 ? 127 : 16383);
            CHECK((type == 4 || type == 7) && end - p >= n);
            const unsigned from = (step ? 64 : 128)*cpp, to = 64*cpp;
            auto va = [](const uint32_t *w){ return uint64_t(w[1]) << 32 | w[0]; };
            if (type == 4) {
                switch ((h >> 8) & 0x3ffff) {
                case 0x8505:
                    CHECK(step < 2 && n == 2 && !p[0] &&
                          p[1] == ((((16u >> step)-1) << 16) | ((32u >> step)-1)));
                    coords = true;
                    break;
                case 0xb2c0:
                    CHECK(n == 5 && (p[0] & (1u<<16)) && va(p+2) == base && p[4] == from*8);
                    src = true;
                    break;
                case 0x8c17:
                    CHECK(n == 4 && step < 2 && va(p+1) == base+from*(32u >> step) && p[3] == to/64);
                    dst = true;
                    break;
                }
            } else if (h == sm8850gpu::pkt7(0x2c,1)) {
                CHECK(step < 2 && src && dst && coords && *p == 3 && !dirty);
                base += from*(32u >> step++);
                src = dst = coords = false;
                dirty = 1;
            } else if (dirty && h == sm8850gpu::pkt7(0x46,1)) {
                CHECK((dirty==1 && *p==0x21) || (dirty==2 && *p==0x19) ||
                      (dirty==3 && *p==0x31) || (dirty==6 && *p==0x33));
                ++dirty;
            } else if (dirty && h == sm8850gpu::pkt7(0x3a,0)) {
                CHECK(step==1 && dirty==5);
                ++dirty;
            } else if (dirty && h == sm8850gpu::cpWaitForIdle) {
                if (step==1 && dirty==4) {
                    ++dirty; // WFI is required before the CCHE register write.
                } else {
                    CHECK(dirty==(step==1 ? 7u : 4u));
                    ++clean;
                    dirty=0;
                }
            }
            p += n;
        }
        CHECK(step == 2 && clean == 2 && base+64*8*cpp <= host.bo(source).va+host.bo(source).bytes);
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        constexpr uint64_t handle=UINT64_C(0x100000001);
        if (method==NativeAdrenoMethodBoImport) {
            CHECK(!imported && n==sizeof(NativeAdrenoAbiBoImport) && bytes==sizeof(NativeAdrenoAbiBoAllocReply));
            const auto &arg=*static_cast<const NativeAdrenoAbiBoImport *>(in);
            CHECK(arg.address && !(arg.address%4096) && arg.bytes && !(arg.bytes%4096));
            imported=arg.address;
            *static_cast<NativeAdrenoAbiBoAllocReply *>(out)={handle};
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoMap && static_cast<const NativeAdrenoAbiBoMap *>(in)->handle==handle) {
            const auto &arg=*static_cast<const NativeAdrenoAbiBoMap *>(in);
            CHECK(imported && arg.permissions==3 && arg.writeback==1 && arg.shareability==3 &&
                  arg.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport && arg.iova && !(arg.iova%4096));
            *static_cast<NativeAdrenoAbiBoMapReply *>(out)={arg.iova};
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoFree && static_cast<const NativeAdrenoAbiBoFree *>(in)->handle==handle) {
            CHECK(imported && !host.busy);
            imported=0;
            return kIOReturnSuccess;
        }
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
        if (image.clearing) return image.verifyStore(host);
        if (blitSuffix && !expected) {
            CHECK(host.busy && host.batch.buffer_count == 1);
            NativeAdrenoAbiWaitFence req{};
            CHECK(in && n == sizeof(req) && !out && !bytes);
            std::memcpy(&req, in, n);
            CHECK(req.fence == host.events.submissions);
            host.replay(host.batch.buffers[0]);
            blitSuffix = false;
            host.busy = false;
            ++host.events.waits;
            return kIOReturnSuccess;
        }
        if (image.batched) CHECK(!image.verifyStore(host));
        if (mip) verifyMips(host.batch.buffers[0]);
        CHECK(host.busy && expected && host.batch.buffer_count == 1u+image.batched+bool(mip));
        NativeAdrenoAbiWaitFence req{};
        CHECK(in && n == sizeof(req) && !out && !bytes);
        std::memcpy(&req, in, n);
        CHECK(req.fence == host.events.submissions);
        verify(host.batch.buffers[image.batched+bool(mip)]);
        expected = 0;
        host.busy = false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};

xMetalDevice *openDevice(Events &ev, Inspect *&trace)
{
    auto ch = std::make_unique<Inspect>(ev);
    trace = ch.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch), session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}

MTLRenderPipelineDescriptor *pipeline()
{
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
    auto l = [MTLVertexDescriptor vertexDescriptor];
    l.attributes[0].format = MTLVertexFormatFloat4;
    l.attributes[1].format = MTLVertexFormatFloat2;
    l.attributes[1].offset = 16;
    l.attributes[3].format = MTLVertexFormatFloat4;
    l.attributes[3].offset = 24;
    l.layouts[0].stride = 40;
    pd.vertexDescriptor = l;
    return pd;
}

void run(NSString *file, NSString *vs, NSString *fs, bool half, bool moved, Events &ev, Events &other)
{
    Inspect *trace = nullptr, *peer = nullptr;
    auto d = openDevice(ev, trace), foreign = openDevice(other, peer);
    auto q = [d newCommandQueue];
    NSError *err = nil;
    auto lib = [d newLibraryWithFile:file error:&err];
    auto v = [lib newFunctionWithName:vs], f = [lib newFunctionWithName:fs];
    CHECK(q && lib && !err && v && f);
    for (unsigned i = 0; i < 7; ++i) @autoreleasepool {
        auto bad = pipeline();
        if (i == 0) bad.colorAttachments[1].pixelFormat = MTLPixelFormat(999);
        if (i == 1) {
            bad.colorAttachments[1].blendingEnabled = YES;
            bad.colorAttachments[1].destinationRGBBlendFactor = MTLBlendFactorSource1Color;
        }
        if (i == 2) bad.colorAttachments[2].pixelFormat = MTLPixelFormatBGRA10_XR;
        if (i == 3) bad.vertexDescriptor.attributes[1].format = MTLVertexFormatFloat4;
        if (i == 4) bad.vertexDescriptor.layouts[0].stride = 39;
        if (i == 5) bad.vertexDescriptor.attributes[0].bufferIndex = 2;
        if (i == 6) bad.vertexDescriptor.layouts[0].stepRate = 2;
        CHECK(![d newRenderPipelineStateWithDescriptor:bad vertexFunction:v fragmentFunction:f error:&err]);
        CHECK(err && !ev.allocations);
    }
    auto pd = pipeline();
    auto state = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
    if (err) std::fprintf(stderr, "%s\n",err.description.UTF8String);
    CHECK(state && !err && ev.allocations == 2);
    {
        // Prove that the real pipeline and the uploaded code both come
        // from the general front end, independent of the old AIR profiles.
        BorrowedResources::Programs live;
        CHECK([state pinPrograms:live] && live.size() == 2);
        using namespace xmetal::air;
        for (unsigned i = 0; i < 2; ++i) {
            std::string reason;
            CHECK(live[i] && live[i]->directGraphics);
            trace->compiled[i] = lib.catalog->compileGraphics(d.chipID, (i ? fs : vs).UTF8String,
                                  i ? Stage::Fragment : Stage::Vertex, {}, reason);
            CHECK(trace->compiled[i] && reason.empty());
        }
    }
    pd.vertexDescriptor.layouts[0].stride = MTLBufferLayoutStrideDynamic;
    auto dynamic=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
    CHECK(dynamic && !err && ev.allocations==2);
    pd.vertexDescriptor.layouts[0].stride = 1;
    pd.colorAttachments[1].pixelFormat = MTLPixelFormatInvalid;
    auto target = [&](MTLPixelFormat fmt, NSUInteger w, bool write) {
        auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:29 mipmapped:NO];
        t.usage = MTLTextureUsageShaderRead | (write ? MTLTextureUsageRenderTarget : 0);
        t.storageMode = MTLStorageModeShared;
        return [d newTextureWithDescriptor:t];
    };
    auto primary = target(MTLPixelFormatBGRA8Unorm, 73, true);
    trace->targets[0] = ev.allocations;
    auto secondary = target(MTLPixelFormatRGBA8Unorm, 73, true);
    trace->targets[1] = ev.allocations;
    auto source = target(MTLPixelFormatRGBA8Unorm, 33, false);
    trace->source = ev.allocations;
    auto shortTarget = target(MTLPixelFormatRGBA8Unorm, 72, true);
    auto buffer = [d newBufferWithLength:176 options:MTLResourceStorageModeShared];
    trace->vertices = ev.allocations;
    auto m = [d newBufferWithLength:80 options:MTLResourceStorageModeShared];
    auto constants = [d newBufferWithLength:48 options:MTLResourceStorageModeShared];
    auto filter = [MTLSamplerDescriptor new];
    filter.minFilter = MTLSamplerMinMagFilterLinear;
    filter.magFilter = MTLSamplerMinMagFilterLinear;
    auto sampler = [d newSamplerStateWithDescriptor:filter], alien = [foreign newSamplerStateWithDescriptor:filter];
    CHECK(primary && secondary && source && shortTarget && buffer && m && constants && sampler && alien);
    const NSUInteger tex = moved ? 31 : 3, slot = moved ? 30 : 1, samp = moved ? 15 : 0;
    for (unsigned i = 0; i < 64; ++i) @autoreleasepool {
        if (i == 37) {
            source = trace->image.render(trace->host,d,q,false,256,128,half);
            trace->source = trace->image.source;
        } else if (i==58) {
            using namespace xmetal::a8xx;
            const auto format=MTLPixelFormatRGBA16Float;
            const unsigned w=half ? 64 : 128;
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:64 mipmapped:YES];
            td.mipmapLevelCount=4;
            td.storageMode=MTLStorageModePrivate;
            td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
            auto root=[d newTextureWithDescriptor:td];
            auto mid=[root newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                              levels:NSMakeRange(1,3) slices:NSMakeRange(0,1)];
            source=[mid newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                               levels:NSMakeRange(1,1) slices:NSMakeRange(0,1)];
            CHECK(source && source.parentTexture==mid && source.parentRelativeLevel==1 && source.mipRoot==root &&
                  source.mipBase==2 && source.width==w/4 && source.height==16 && source.backing==root.backing);
            trace->source=trace->image.source=ev.allocations;
            auto &bo=trace->host.bo(trace->source);
            auto &view=trace->image.view;
            ImageSpec spec{Format::RGBA16Float,Placement::PreferCompressed,w,64,Color|Sampled};
            spec.levels=4; spec.baseLevel=2; spec.viewLevels=1;
            CHECK(bindImage(spec,bo.va,bo.bytes,view) && view.metadata==bo.va+8192 &&
                  view.pixels==bo.va+(half?65536:98304) && view.layout.rowBytes==512);
        } else if ((i >= 38 && i < 41) || i==45) {
            using namespace xmetal::a8xx;
            const MTLPixelFormat formats[]{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,
                                           MTLPixelFormatRGBA16Float,MTLPixelFormatBGR10A2Unorm};
            const MTLPixelFormat sampled[]{MTLPixelFormatRGBA8Unorm_sRGB,MTLPixelFormatBGRA8Unorm_sRGB,
                                           MTLPixelFormatRGBA16Float,MTLPixelFormatBGR10A2Unorm};
            const Format fdl[]{Format::RGBA8Unorm_sRGB,Format::BGRA8Unorm_sRGB,Format::RGBA16Float,Format::BGR10A2Unorm};
            const unsigned j=i==45 ? 3 : i-38, pitch=j==2 ? 512 : 256;
            if (j==3) {
                filter.mipFilter=MTLSamplerMipFilterNotMipmapped;
                filter.maxAnisotropy=1;
                sampler=[d newSamplerStateWithDescriptor:filter];
                trace->mip=0;
            }
            auto b=[d newBufferWithLength:4096+32*pitch options:MTLResourceStorageModeShared];
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[j] width:61 height:32 mipmapped:NO];
            t.storageMode=MTLStorageModeShared;
            t.usage=MTLTextureUsageShaderRead | (j>=2 ? 0 : MTLTextureUsagePixelFormatView);
            auto view=[b newLinearTextureWithDescriptor:t offset:4096 bytesPerRow:pitch bytesPerImage:32*pitch];
            CHECK(view && view.buffer==b && ![b newLinearTextureWithDescriptor:t offset:4096
                bytesPerRow:pitch bytesPerImage:32*pitch-1]);
            CHECK(![b newTextureWithDescriptor:t offset:4095 bytesPerRow:pitch]);
            CHECK(![b newTextureWithDescriptor:t offset:4096 bytesPerRow:pitch-4]);
            source=[view newTextureViewWithPixelFormat:sampled[j]];
            CHECK(source && source.bufferOffset==4096 && source.buffer==b && source.pixelFormat==sampled[j]);
            CHECK(![view newTextureViewWithPixelFormat:sampled[(j+1)%4]]);
            trace->image={};
            trace->source=ev.allocations;
            auto &bo=trace->host.bo(trace->source);
            ImageSpec spec{fdl[j],Placement::Linear,61,32,Sampled,1,pitch,4096};
            CHECK(bindImage(spec,bo.va,bo.bytes,trace->linear));
        } else if (i==41) {
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:256 height:128 mipmapped:NO];
            td.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode=MTLStorageModeMemoryless;
            source=[d newTextureWithDescriptor:td];
            CHECK(source && !source.allocatedSize);
        } else if (i==46) {
            buffer=[d newBufferWithLength:208 options:MTLResourceStorageModeShared];
            trace->vertices=ev.allocations;
            trace->stride=48;
        } else if (i > 41 && i<45) {
            using namespace xmetal::a8xx;
            const MTLPixelFormat formats[]{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA16Float};
            const MTLPixelFormat sampled[]{MTLPixelFormatRGBA8Unorm_sRGB,MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA16Float};
            const Format fdl[]{Format::RGBA8Unorm_sRGB,Format::BGRA8Unorm_sRGB,Format::RGBA16Float};
            const unsigned j=i-42;
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[j] width:257 height:129 mipmapped:YES];
            t.storageMode=MTLStorageModeShared;
            t.usage=MTLTextureUsageShaderRead | (j==2 ? 0 : MTLTextureUsagePixelFormatView);
            auto root=[d newTextureWithDescriptor:t];
            source=[root newTextureViewWithPixelFormat:sampled[j] textureType:MTLTextureType2D
                                                levels:NSMakeRange(2,3) slices:NSMakeRange(0,1)];
            CHECK(root.mipmapLevelCount==9 && source.width==64 && source.height==32 && source.mipmapLevelCount==3);
            filter.mipFilter=j ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
            filter.maxAnisotropy=j==2 ? 8 : 1;
            sampler=[d newSamplerStateWithDescriptor:filter];
            CHECK(sampler);
            trace->source=ev.allocations;
            trace->mip=j+1;
            auto &bo=trace->host.bo(trace->source);
            ImageSpec spec{fdl[j],Placement::Linear,257,129,Sampled};
            spec.levels=9;
            spec.baseLevel=2;
            spec.viewLevels=3;
            CHECK(bindImage(spec,bo.va,bo.bytes,trace->linear));
            CHECK(!bindImage(spec,bo.va,trace->linear.layout.bytes-1,trace->linear));
            spec.viewLevels=8;
            CHECK(!bindImage(spec,bo.va,bo.bytes,trace->linear));
        }
        const bool blitAfter = i == 34;
        const bool ok = i < 6 || i == 31 || blitAfter || (i >= 37 && i != 41 && i<50) || (i>=58 && i<=60);
        const unsigned draws = i == 4 ? 2 : 1;
        auto cmd = (i == 1 || i == 5 || i == 33 || i == 44 || i == 60) ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
        xMetalBuffer *shared=nil;
        if (i>=59) {
            const size_t page=getpagesize();
            if (i==60) {
                void *ptr=nullptr;
                CHECK(!posix_memalign(&ptr,page,page));
                std::memset(ptr,0,page);
                shared=[d newBufferWithBytesNoCopy:ptr length:page options:0 deallocator:^(void *p,NSUInteger){std::free(p);}];
            } else if (i==62) {
                auto desc=targetDescriptor(64,64);
                auto surface=makeImage(desc.width,desc.height,256,16384);
                CHECK(surface);
                shared=[d newBufferWithIOSurface:surface];
                CFRelease(surface);
            } else {
                auto desc=[MTLHeapDescriptor new];
                desc.storageMode=MTLStorageModeShared;
                desc.hazardTrackingMode=MTLHazardTrackingModeTracked;
                desc.size=page;
                auto heap=[d newHeapWithDescriptor:desc];
                shared=[heap newBufferWithLength:96+(half?16:32)-(i==61) options:0];
            }
            CHECK(shared && trace->imported==uintptr_t(shared.contents) && !shared.backing->contents());
            if (i==63) {
                auto blit=[cmd blitCommandEncoder];
                [blit fillBuffer:shared range:NSMakeRange(16,4) value:0];
                [blit endEncoding];
            }
        }
        if (trace->mip) {
            auto blit = [cmd blitCommandEncoder];
            [blit generateMipmapsForTexture:source];
            [blit endEncoding];
        }
        trace->image.batched = i == 37 || i == 58;
        if (trace->image.batched) trace->image.clear(cmd,source);
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        for (unsigned k = 0; k < 2; ++k) {
            // MRT self-sampling is now supported via feedback snapshots when initialized;
            // keep i==15/16 as negative rejections by leaving the sampled target DontCare.
            pass.colorAttachments[k].loadAction = (i == 15 + k) ? MTLLoadActionDontCare : MTLLoadActionLoad;
            pass.colorAttachments[k].storeAction = MTLStoreActionStore;
        }
        if (i>=46) pass.colorAttachments[1].storeAction=MTLStoreActionUnknown;
        if (i == 6) pass.colorAttachments[1].loadAction = MTLLoadAction(99);
        if (i == 7) pass.colorAttachments[1].storeAction = MTLStoreActionMultisampleResolve;
        if (i == 8) pass.colorAttachments[2].loadAction = MTLLoadActionClear;
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass colorTexture:primary
                        secondaryTexture:i == 9 ? primary : i == 10 ? shortTarget : i == 11 ? source : secondary];
        if ((!enc) != (i >= 6 && i <= 11)) std::fprintf(stderr,"unexpected pass %u encoder=%d\n",i,bool(enc));
        CHECK((!enc) == (i >= 6 && i <= 11));
        if (enc) {
            [enc setRenderPipelineState:i>=46 && i!=53 ? dynamic : state];
            uint32_t data[40]{vertexMarker}, bounds[8]{boundsMarker}, rect[4]{};
            if (i == 2 || i == 5 || i == 12)
                [enc setVertexBytes:data length:i == 12 ? 159 : sizeof(data) atIndex:0];
            else if (i==46) {
                uint32_t expanded[48]{vertexMarker};
                [enc setVertexBytes:expanded length:sizeof(expanded) attributeStride:48 atIndex:0];
                expanded[0]=0;
            } else if (i==47) {
                [enc setVertexBuffer:buffer offset:0 attributeStride:40 atIndex:0];
                [enc setVertexBufferOffset:16 attributeStride:48 atIndex:0];
            } else if (i==48) {
                const NSUInteger strides[]{48,MTLAttributeStrideStatic}, offsets[]{16,0};
                const id<MTLBuffer> list[]{(id<MTLBuffer>)buffer,nil};
                [enc setVertexBuffers:list offsets:offsets attributeStrides:strides withRange:NSMakeRange(0,2)];
            } else if (i>=49 && i!=50) {
                [enc setVertexBuffer:buffer offset:16 attributeStride:i==51?36:i==52?52:48 atIndex:0];
                if (i==54) [enc setVertexBuffer:buffer offset:16 atIndex:0];
            }
            else {
                [enc setVertexBuffer:buffer offset:0 atIndex:0];
                [enc setVertexBufferOffset:i == 13 ? 20 : 16 atIndex:0];
            }
            data[0] = 0;
            auto matrix=shared && i!=62 ? shared : m;
            [enc setVertexBuffer:matrix offset:0 atIndex:2];
            [enc setVertexBufferOffset:i == 14 ? 4 : 16 atIndex:2];
            [enc setVertexBytes:rect length:sizeof(rect) atIndex:3];
            if (i == 0) {
                std::array<uint8_t,4096> scratch{};
                for (unsigned n : {64u, 65u, 256u, 257u, 4096u}) {
                    [enc setVertexBytes:scratch.data() length:n atIndex:25];
                    [enc setFragmentBytes:scratch.data() length:n atIndex:25];
                }
            }
            [enc setFragmentTexture:i == 15 ? primary : i == 16 ? secondary : source atIndex:tex];
            [enc setFragmentSamplerState:i == 17 ? alien : sampler atIndex:samp];
            if (i==43) [enc setFragmentSamplerState:sampler lodMinClamp:0.25f lodMaxClamp:1.5f atIndex:samp];
            if (i==44) {
                const id<MTLSamplerState> list[]{(id<MTLSamplerState>)sampler};
                float low=0.5f, high=1;
                [enc setFragmentSamplerStates:list lodMinClamps:&low lodMaxClamps:&high withRange:NSMakeRange(samp,1)];
                low=high=0;
            }
            if (i==55) [enc setFragmentSamplerState:sampler lodMinClamp:2 lodMaxClamp:1 atIndex:samp];
            if (i==56) [enc useResource:(id<MTLResource>)source usage:MTLResourceUsageRead stages:MTLRenderStages(0)];
            if (i==57) [enc useResource:(id<MTLResource>)source usage:MTLResourceUsage(0)];
            if (i==49) {
                const id<MTLResource> resources[]{(id<MTLResource>)source,(id<MTLResource>)m};
                [enc useResources:resources count:2 usage:MTLResourceUsageRead stages:MTLRenderStageVertex|MTLRenderStageFragment];
                auto hd=[MTLHeapDescriptor new];
                hd.storageMode=MTLStorageModeShared;
                hd.hazardTrackingMode=MTLHazardTrackingModeTracked;
                hd.size=65536;
                auto heap=[d newHeapWithDescriptor:hd];
                CHECK(heap);
                const id<MTLHeap> heaps[]{(id<MTLHeap>)heap};
                [enc useHeaps:heaps count:1];
            }
            if (i == 18) [enc setFragmentSamplerState:nil atIndex:samp];
            if (i == 19) [enc setVertexBuffer:buffer offset:buffer.length atIndex:2];
            if (i == 20) [enc setFragmentTexture:nil atIndex:tex];
            if (i == 21) [enc setVertexBuffer:nil offset:0 atIndex:0];
            if (i == 22) [enc setVertexBufferOffset:0 atIndex:1];
            if (i == 23) [enc setVertexBuffer:buffer offset:0 atIndex:31];
            if (i == 24) [enc setFragmentSamplerState:sampler atIndex:16];
            if (i == 25) [enc setVertexBytes:data length:4097 atIndex:2];
            if (i == 26) [enc setFragmentBytes:bounds length:4097 atIndex:slot];
            if (i == 27) [enc setVertexBytes:data length:63 atIndex:2];
            if (i == 28) [enc setVertexBufferOffset:80 atIndex:2];
            // A VM page may be larger than the public logical allocation.
            // Neither immediate input may consume bytes from its page tail.
            const auto *tail = static_cast<const uint8_t *>(buffer.contents) + buffer.length - 1;
            if (i == 35) [enc setVertexBytes:tail length:16 atIndex:3];
            if (i == 36) [enc setFragmentBytes:tail length:32 atIndex:slot];
            if (i == 33) @autoreleasepool {
                auto tmp = [d newSamplerStateWithDescriptor:filter];
                [enc setFragmentSamplerState:tmp atIndex:samp];
            }
            auto *map = static_cast<uint32_t *>(matrix.contents);
            map[4] = 0;
            for (unsigned j = 0; j < draws; ++j) {
                bounds[0] = boundsMarker + j;
                if (shared) {
                    [enc setFragmentBuffer:shared offset:96 atIndex:slot];
                } else if (i == 3) {
                    [enc setFragmentBuffer:constants offset:0 atIndex:slot];
                    [enc setFragmentBufferOffset:16 atIndex:slot];
                    static_cast<uint32_t *>(constants.contents)[4] = bounds[0];
                } else if (i == 29) {
                    [enc setFragmentBytes:bounds length:0 atIndex:slot];
                } else {
                    [enc setFragmentBytes:bounds length:(half ? 16 : 32) - (i == 30) atIndex:slot];
                }
                // A trailing vertex in the second list must not fail the preceding draw.
                const auto primitive = i == 31 ? MTLPrimitiveTypeLine :
                    (i == 4 && j == 1 ? MTLPrimitiveTypeTriangle : MTLPrimitiveTypeTriangleStrip);
                [enc drawPrimitives:primitive
                        vertexStart:i == 32 ? NSUIntegerMax : 0 vertexCount:i == 31 ? 3 : 4];
                bounds[0] = 0;
            }
            [enc setFragmentSamplerState:nil atIndex:samp];
            if (i>=46) [enc setColorStoreAction:MTLStoreActionStore atIndex:1];
            [enc setVertexBuffer:nil offset:0 atIndex:0];
            [enc setVertexBuffer:nil offset:0 atIndex:2];
            [enc endEncoding];
            map[4] = matrixMarker;
            if (shared && i!=62) map[24]=boundsMarker;
            if (i == 34) {
                auto blit = [cmd blitCommandEncoder];
                [blit fillBuffer:m range:NSMakeRange(0,4) value:0];
                [blit endEncoding];
            }
        }
        auto submits = ev.submissions, allocs = ev.allocations;
        trace->expected = ok ? draws : 0;
        trace->immediate = i == 2 || i == 5 || i==46;
        trace->blitSuffix = blitAfter;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (ok != (cmd.status == MTLCommandBufferStatusCompleted))
            std::fprintf(stderr, "mode %u %s\n", i, cmd.error.description.UTF8String);
        CHECK(!trace->expected && !trace->blitSuffix && ev.submissions == submits + unsigned(ok) + unsigned(blitAfter));
        if (ok) {
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
            CHECK(ev.allocations == allocs + 1u + trace->image.batched + bool(trace->mip) + (1u + trace->immediate) * draws + (blitAfter ? 2u : 0u));
            if (blitAfter) CHECK(static_cast<const uint32_t *>(m.contents)[0] == 0);
        } else CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence && cmd.error);
        if (shared) CHECK(shared.contents);
    }
    CHECK(ev.submissions == 25 && ev.waits == 25 && !other.submissions);
    std::printf("PASS %s + %s, 25 submissions (incl. Draw->Blit 2-segment barrier), line and triangle list tails, heap and no-copy VS/FS constants, private RGBA16F mip STORE and sample, late STORE, dynamic VFD strides, mip LOD clamps, offset views including BGR10A2, exact air2nir ISA, no repeated uploads\n",
                vs.UTF8String, fs.UTF8String);
}

struct OptionalInspect final : Channel {
    HostChannel host;
    uint64_t optTexVA = 0;
    std::array<uint32_t, 4> optSampler{};
    bool expectNullOpt = false;
    explicit OptionalInspect(Events &ev) : host(ev) { host.allowBatch = true; }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
        CHECK(host.busy && host.batch.buffer_count == 1);
        const auto &cmd = host.batch.buffers[0];
        const auto &ib = host.bo(cmd.handle);
        const auto *p = static_cast<const uint32_t *>(ib.data), *end = p + cmd.bytes / 4;
        CHECK(size_t(end - p) > sm8850gpu::context::prefixWords);
        const uint32_t prefix = 0x40000000u | (uint32_t(!__builtin_parity(0xa9e4u)) << 27) |
                                (0xa9e4u << 8) | (uint32_t(!__builtin_parity(2u)) << 7) | 2u;
        auto it = std::find(p + sm8850gpu::context::prefixWords, end, prefix);
        CHECK(end - it > 2);
        const uint64_t desc = it[1] | (uint64_t(it[2]) << 32);
        const auto *table = reinterpret_cast<const uint32_t *>(host.translate(desc, 160, 1));
        CHECK(table);
        const uint64_t mainVA = table[0] | (uint64_t(table[1] & 0x1ffffu) << 32);
        CHECK(mainVA != 0);
        optTexVA = table[16] | (uint64_t(table[17] & 0x1ffffu) << 32);
        if (expectNullOpt) {
            CHECK(std::all_of(table + 16, table + 32, [](uint32_t w) { return w == 0; }));
        } else {
            CHECK(optTexVA != 0);
        }
        std::copy(table + 36, table + 40, optSampler.begin());
        CHECK((optSampler[0] || optSampler[1]) && optSampler[3] == 0);
        host.busy = false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};

void testOptionalNullTexture(NSString *path)
{
    NSString *fixturePath = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"optional-null-texture.metallib"];
    NSData *fixture = [NSData dataWithContentsOfFile:fixturePath];
    if (!fixture) {
        std::puts("SKIP optional-null-texture.metallib subtests (optional fixture unavailable)");
        return;
    }

    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<OptionalInspect>(ev);
        auto *trace = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [d newCommandQueue];
        CHECK(d && q);

        auto blob = dispatch_data_create(fixture.bytes, fixture.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        auto lib = [d newLibraryWithData:blob error:&error];
        CHECK(lib && !error);
        auto vs = [lib newFunctionWithName:@"optionalNullVert"];
        auto fs = [lib newFunctionWithName:@"optionalNullFrag"];
        CHECK(vs && fs);

        auto pd = [MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        auto vd = [MTLVertexDescriptor vertexDescriptor];
        vd.attributes[0].format = MTLVertexFormatFloat4;
        vd.attributes[0].offset = 0;
        vd.attributes[0].bufferIndex = 0;
        vd.attributes[1].format = MTLVertexFormatFloat2;
        vd.attributes[1].offset = 16;
        vd.attributes[1].bufferIndex = 0;
        vd.layouts[0].stride = 24;
        pd.vertexDescriptor = vd;
        auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
        CHECK(pso && !error);

        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                     width:16 height:16 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        auto target = [d newTextureWithDescriptor:td];
        auto badOpt = [d newTextureWithDescriptor:td];
        td.usage = MTLTextureUsageShaderRead;
        auto mainTex = [d newTextureWithDescriptor:td];
        auto realOpt = [d newTextureWithDescriptor:td];
        auto vbo = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        CHECK(target && badOpt && mainTex && realOpt && vbo);

        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = target;
        pass.loadAction = MTLLoadActionLoad;
        pass.storeAction = MTLStoreActionStore;

        // 1. Optional is_null_texture slot 11 left unbound -> all-zero 64-byte hardware null descriptor.
        std::array<uint32_t, 4> nullSampler{};
        {
            trace->expectNullOpt = true;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setFragmentTexture:mainTex atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(trace->optTexVA == 0);
            nullSampler = trace->optSampler;
        }
        // 2. Real texture bound at slot 11 -> uses real texture descriptor.
        {
            trace->expectNullOpt = false;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setFragmentTexture:mainTex atIndex:0];
            [enc setFragmentTexture:realOpt atIndex:11];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            CHECK(trace->optTexVA == realOpt.backing->gpuAddress() && trace->optSampler == nullSampler);
        }
        // 3. Explicit setFragmentTexture:nil atIndex:11 (Celosia petal 5) + unretained command buffer
        //    emits the all-zero hardware null texture descriptor without retaining or allocating a texture BO.
        {
            trace->expectNullOpt = true;
            auto cmd = [q commandBufferWithUnretainedReferences];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setFragmentTexture:mainTex atIndex:0];
            [enc setFragmentTexture:realOpt atIndex:11];
            [enc setFragmentTexture:nil atIndex:11];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            CHECK(trace->optTexVA == 0 && trace->optSampler == nullSampler);
        }
        // 4. Required slot 0 left nil -> still rejected even when slot 11 is bound.
        {
            const auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setFragmentTexture:realOpt atIndex:11];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence &&
                  ev.submissions == before);
        }
        // 5. Invalid non-ShaderRead texture bound at optional slot 11 -> rejected (never masked by fallback).
        {
            const auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setFragmentTexture:mainTex atIndex:0];
            [enc setFragmentTexture:badOpt atIndex:11];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence &&
                  ev.submissions == before);
        }
        CHECK(ev.submissions == 3 && ev.waits == 3);
    }
    CHECK(ev.waitForClose());
    CHECK(ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS optional is_null_texture native null descriptor (unbound, real, explicit nil + unretained, required nil rejected, invalid bind rejected, zero leak)");
}

void testCrossEngineVertexBarrier(NSString *file)
{
    struct BarrierWire final : Channel {
        HostChannel host;
        std::vector<uint32_t> chunkSizes;
        explicit BarrierWire(Events &e) : host(e) { host.allowBatch = true; }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && host.batch.buffer_count >= 1);
            chunkSizes.push_back(host.batch.buffer_count);
            // Replay any blit IB in this segment so vertex/uniform mutations take effect on segment 0.
            for (uint32_t i = 0; i < host.batch.buffer_count; ++i) {
                const auto &ib = host.batch.buffers[i];
                const auto *w = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
                if (ib.bytes && w[0] == 0x70758005u)
                    host.replay(ib);
            }
            host.busy = false;
            ++host.events.waits;
            return kIOReturnSuccess;
        }
    };

    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<BarrierWire>(ev);
        auto *wire = ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q = [d newCommandQueue];
        NSError *err = nil;
        auto lib = [d newLibraryWithFile:file error:&err];
        auto vs = [lib newFunctionWithName:@"panel32"], fs = [lib newFunctionWithName:@"border32"];
        CHECK(lib && !err && vs && fs);
        auto pso = [d newRenderPipelineStateWithDescriptor:pipeline() vertexFunction:vs fragmentFunction:fs error:&err];
        CHECK(pso && !err);
        auto makeTex = [&](MTLPixelFormat fmt, NSUInteger w, bool write) {
            auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:29 mipmapped:NO];
            t.usage = MTLTextureUsageShaderRead | (write ? MTLTextureUsageRenderTarget : 0);
            t.storageMode = MTLStorageModeShared;
            return [d newTextureWithDescriptor:t];
        };
        auto primary = makeTex(MTLPixelFormatBGRA8Unorm, 73, true);
        auto secondary = makeTex(MTLPixelFormatRGBA8Unorm, 73, true);
        auto source = makeTex(MTLPixelFormatRGBA8Unorm, 33, false);
        auto vbo = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto vboOther = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto ubo = [d newBufferWithLength:128 options:MTLResourceStorageModeShared];
        auto sampler = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        CHECK(primary && secondary && source && vbo && vboOther && ubo && sampler);
        std::memset(vbo.contents, 0, 256);
        std::memset(vboOther.contents, 0, 256);
        std::memset(ubo.contents, 0, 128);
        uint32_t rect[4]{}, bounds[8]{};
        auto makePass = [&] {
            auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
            for (unsigned k = 0; k < 2; ++k) {
                pass.colorAttachments[k].loadAction = MTLLoadActionLoad;
                pass.colorAttachments[k].storeAction = MTLStoreActionStore;
            }
            return pass;
        };
        auto recordDraw = [&](xMetalRenderCommandEncoder *enc, xMetalBuffer *vb) {
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb offset:0 atIndex:0];
            [enc setVertexBuffer:ubo offset:0 atIndex:2];
            [enc setVertexBytes:rect length:sizeof(rect) atIndex:3];
            [enc setFragmentTexture:source atIndex:3];
            [enc setFragmentSamplerState:sampler atIndex:0];
            [enc setFragmentBytes:bounds length:sizeof(bounds) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        };

        // 1. Blit(fill vertex buffer) -> Transformed Draw(reads vertex buffer):
        //    gpuReads[] does NOT trigger readsPreparedDataFrom -> auto-splits across 2 segments!
        {
            wire->chunkSizes.clear();
            auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit fillBuffer:vbo range:NSMakeRange(0, 64) value:0x5a];
            [blit endEncoding];
            auto enc = [cmd renderCommandEncoderWithDescriptor:makePass() colorTexture:primary secondaryTexture:secondary];
            recordDraw(enc, vbo);
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(ev.submissions == before + 2 && ev.waits == ev.submissions && wire->chunkSizes.size() == 2);
            CHECK(static_cast<const uint8_t *>(vbo.contents)[0] == 0x5a);
        }

        // 2. Multi-draw pass where Draw 0 reads vboOther and Draw 1 reads vbo written by prior Blit:
        //    Splits cleanly at passStart so the whole render pass stays intact in segment 1.
        {
            wire->chunkSizes.clear();
            auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit fillBuffer:vbo range:NSMakeRange(0, 64) value:0x7c];
            [blit endEncoding];
            auto enc = [cmd renderCommandEncoderWithDescriptor:makePass() colorTexture:primary secondaryTexture:secondary];
            recordDraw(enc, vboOther);
            recordDraw(enc, vbo);
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            CHECK(ev.submissions == before + 2 && wire->chunkSizes.size() == 2);
            CHECK(static_cast<const uint8_t *>(vbo.contents)[0] == 0x7c);
        }

        // 3. Blit(fill uniform buffer) -> Transformed Draw(reads uniform buffer):
        //    reads[] IS CPU-prepared -> MUST still reject with kIOReturnUnsupported!
        {
            auto before = ev.submissions;
            auto cmd = [q commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit fillBuffer:ubo range:NSMakeRange(0, 16) value:0x11];
            [blit endEncoding];
            auto enc = [cmd renderCommandEncoderWithDescriptor:makePass() colorTexture:primary secondaryTexture:secondary];
            recordDraw(enc, vbo);
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence);
            CHECK(ev.submissions == before);
        }

        // 4. Transformed Draw(reads uniform buffer) -> Blit(fill uniform buffer):
        //    Draw reads pre-blit uniform on CPU during preparation, then segment 1 blits -> SUCCEEDS in 2 segments!
        {
            wire->chunkSizes.clear();
            auto before = ev.submissions;
            std::memset(ubo.contents, 0x22, 16);
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:makePass() colorTexture:primary secondaryTexture:secondary];
            recordDraw(enc, vbo);
            [enc endEncoding];
            auto blit = [cmd blitCommandEncoder];
            [blit fillBuffer:ubo range:NSMakeRange(0, 16) value:0x33];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            CHECK(ev.submissions == before + 2 && wire->chunkSizes.size() == 2);
            CHECK(static_cast<const uint8_t *>(ubo.contents)[0] == 0x33);
        }

        // 5. Blit(fill disjoint uniform buffer slice [64..80)) -> Transformed Draw(reads ubo[0..64)):
        //    Disjoint range in shared buffer does NOT overlap CPU-prepared uniform -> SUCCEEDS in 2 segments!
        {
            wire->chunkSizes.clear();
            auto before = ev.submissions;
            std::memset(ubo.contents, 0x44, 128);
            auto cmd = [q commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit fillBuffer:ubo range:NSMakeRange(64, 16) value:0x88];
            [blit endEncoding];
            auto enc = [cmd renderCommandEncoderWithDescriptor:makePass() colorTexture:primary secondaryTexture:secondary];
            recordDraw(enc, vbo);
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
            CHECK(ev.submissions == before + 2 && wire->chunkSizes.size() == 2);
            CHECK(static_cast<const uint8_t *>(ubo.contents)[0] == 0x44 &&
                  static_cast<const uint8_t *>(ubo.contents)[64] == 0x88);
        }
    }
    CHECK(ev.waitForClose());
    CHECK(ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS cross-engine Blit->Draw(gpuReads), multi-draw passStart split, Draw->Blit(UBO) barrier, and Blit->Draw(UBO) rejection");
}

void testEmitPrologueAndVscChecks(NSString *file)
{
    namespace tg = sm8850gpu::draw::transformed;
    // 1. emitPrologue=true vs emitPrologue=false IB2 byte-identity.
    {
        Events ev;
        @autoreleasepool {
            auto ch = std::make_unique<HostChannel>(ev);
            ch->device.va_size = 64u << 20;
            ch->params.max_bo_bytes = 16u << 20;
            std::shared_ptr<Session> s;
            CHECK(!Session::open(std::move(ch), s));
            auto d = [[xMetalDevice alloc] initWithSession:s];
            NSError *err = nil;
            auto lib = [d newLibraryWithFile:file error:&err];
            CHECK(lib && !err);
            auto vsFn = [lib newFunctionWithName:@"panel32"];
            auto fsFn = [lib newFunctionWithName:@"border32"];
            auto pso = [d newRenderPipelineStateWithDescriptor:pipeline() vertexFunction:vsFn fragmentFunction:fsFn error:&err];
            CHECK(pso && !err);
            BorrowedResources::Programs progs;
            CHECK([pso pinPrograms:progs] && progs.size() == 2);
            const auto &vs = progs[0]->primary;
            const auto &fs = progs[1]->primary;
            CHECK(vs && fs);
            geometry::VertexLayout vl{};
            vl.count = 3;
            vl.attributes[0] = {0, 0, 0, 40, geometry::AttributeFormat::Float4, false, 1};
            vl.attributes[1] = {1, 0, 16, 40, geometry::AttributeFormat::Float2, false, 1};
            vl.attributes[2] = {3, 0, 24, 40, geometry::AttributeFormat::Float4, false, 1};
            sm8850gpu::graphics::transformed::Pipeline pipe{};
            CHECK(tg::linkPipeline(*vs, *fs, vl, pipe));
            auto makeMapping = [&](uint64_t handle, uint64_t va, uint64_t bytes, uint32_t perms) {
                const uint64_t aligned = (bytes + 4095ull) & ~4095ull;
                return sm8850gpu::draw::Mapping{s.get(), {handle, va, aligned}, bytes, perms};
            };
            tg::Pass pass{};
            pass.chipId = d.chipID;
            pass.owner = s.get();
            pass.vaStart = s->info().va_start;
            pass.vaBytes = s->info().va_size;
            pass.vertexCode = makeMapping(1, pass.vaStart + 0x10000, vs->binary().code_bytes, 1);
            pass.fragmentCode = makeMapping(2, pass.vaStart + 0x20000, fs->binary().code_bytes, 1);
            pass.commands = makeMapping(3, pass.vaStart + 0x30000, 16384, 1);
            pass.firstVertex = 0; pass.vertexCount = 4; pass.instanceCount = 1;
            pass.width = 64; pass.height = 64;
            pass.primitive = sm8850gpu::draw::Primitive::TriangleStrip;
            pass.layout = vl;
            pass.bufferCount = 1;
            pass.vertices[0] = {0, makeMapping(4, pass.vaStart + 0x40000, 4096, 3), 0, 4};
            pass.targetCount = 2;
            pass.targets[0] = {makeMapping(5, pass.vaStart + 0x50000, 64 * 256, 3), 5, 0,
                               xmetal::air::TextureFormat::BGRA8Unorm, 256,
                               sm8850gpu::draw::Load::Load, sm8850gpu::draw::Store::Store, 15};
            pass.targets[1] = {makeMapping(6, pass.vaStart + 0x60000, 64 * 256, 3), 6, 0,
                               xmetal::air::TextureFormat::RGBA8Unorm, 256,
                               sm8850gpu::draw::Load::Load, sm8850gpu::draw::Store::Store, 15};
            uint8_t zeroUniform[256]{};
            pass.vsCount = uint32_t(vs->interpolated().buffers.size());
            for (unsigned i = 0; i < pass.vsCount; ++i)
                pass.vs[i] = {vs->interpolated().buffers[i].index, zeroUniform, sizeof(zeroUniform), 0, {}, 0};
            pass.fsCount = uint32_t(fs->interpolated().buffers.size());
            for (unsigned i = 0; i < pass.fsCount; ++i)
                pass.fs[i] = {fs->interpolated().buffers[i].index, zeroUniform, sizeof(zeroUniform), 0, {}, 0};
            sm8850gpu::draw::SampledBinding sample{};
            sample.descriptors = makeMapping(7, pass.vaStart + 0x70000, 80, 1);
            sample.source = makeMapping(8, pass.vaStart + 0x80000, 64 * 256, 3);
            sample.texture = {fs->interpolated().sample(0).textureIndex, xmetal::air::TextureFormat::RGBA8Unorm,
                              1, 64, 64, 1, 1, 1, 8, pass.vaStart + 0x80000, 64 * 256, 0, 256, true};
            sample.sampler.index = fs->interpolated().sample(0).samplerIndex;
            sample.sampler.minFilter = sample.sampler.magFilter = sm8850gpu::draw::SampleFilter::Linear;
            sample.sampler.s = sample.sampler.t = sample.sampler.r = sm8850gpu::draw::SampleWrap::ClampToEdge;
            sample.sampler.normalized = true;
            pass.sample = &sample;
            pass.sampleCount = 1;
            tg::Image full{}, noPrologue{};
            CHECK(tg::planInto(*vs, *fs, pass, pipe, full, 0, false, 0, true) == sm8850gpu::draw::Status::Ok);
            CHECK(tg::planInto(*vs, *fs, pass, pipe, noPrologue, 0, false, 0, false) == sm8850gpu::draw::Status::Ok);
            CHECK(full.targetsBegin == sm8850gpu::context::prefixWords + sm8850gpu::draw::detail::sysmemWords);
            CHECK(noPrologue.targetsBegin == 0);
            CHECK(full.words - full.targetsBegin == noPrologue.words);
            CHECK(std::equal(full.commands.begin() + full.targetsBegin,
                             full.commands.begin() + full.words,
                             noPrologue.commands.begin()));
            std::vector<uint32_t> bufA(4096, 0), bufB(4096, 0);
            Allocation boA{}, boB{};
            boA.mapping = {3, pass.vaStart + 0x30000, 16384}; boA.address = bufA.data();
            boB.mapping = {3, pass.vaStart + 0x30000, 16384}; boB.address = bufB.data();
            NativeRenderStream stA{boA, 1024, false}, stB{boB, 1024, false};
            CHECK(!stA.append(full, {64, 64}, std::nullopt, {}, {}, {}, false, true));
            CHECK(!stB.append(full, {64, 64}, std::nullopt, {}, {}, {}, false, true));
            CHECK(!stA.append(full, {64, 64}, std::nullopt, {}, {}, {}, false, true));
            CHECK(!stB.append(noPrologue, {64, 64}, std::nullopt, {}, {}, {}, false, false));
            CHECK(stA.bodyWords == stB.bodyWords && stA.prefix == stB.prefix && stA.tail == stB.tail);
            CHECK(bufA == bufB);
#if XMETAL_VSC
            xMetalBinningView drawVs{};
            CHECK(xmetal_binary_binning(&vs->binary(), &drawVs, nullptr, 0));
            NativeBinning nb{};
            nb.vs = drawVs;
            nb.code = pass.vaStart + 0x10000;
            nb.capacity = 4096;
            std::vector<uint32_t> binBuf(4096, 0);
            auto countBinReg = [&](size_t start, size_t end, uint32_t targetReg) {
                unsigned hits = 0;
                for (size_t i = start; i < end; ) {
                    const uint32_t h = binBuf[i];
                    const uint32_t type = h >> 28;
                    if (type == 4) {
                        const uint32_t reg = (h >> 8) & 0x3ffffu;
                        const uint32_t len = h & 0x7fu;
                        if (reg <= targetReg && targetReg < reg + len) ++hits;
                        i += 1 + len;
                    } else if (type == 7) {
                        i += 1 + (h & 0x3fffu);
                    } else break;
                }
                return hits;
            };
            const uint64_t code0 = pass.vaStart + 0x10000, code1 = pass.vaStart + 0x11000;
            CHECK(nb.append(pass, *vs, drawVs, code0, std::nullopt, binBuf.data()));
            const size_t b1 = nb.serial.bins.bodyWords;
            CHECK(nb.append(pass, *vs, drawVs, code0, std::nullopt, binBuf.data()));
            const size_t b2 = nb.serial.bins.bodyWords;
            CHECK(nb.append(pass, *vs, drawVs, code1, std::nullopt, binBuf.data()));
            const size_t b3 = nb.serial.bins.bodyWords;
            CHECK(countBinReg(0, b1, 0xa81bu) == 1 && countBinReg(0, b1, 0xab00u) == 1);
            CHECK(countBinReg(b1, b2, 0xa81bu) == 0 && countBinReg(b1, b2, 0xab00u) == 0 && b2 - b1 < b1);
            CHECK(countBinReg(b2, b3, 0xa81bu) == 1 && countBinReg(b2, b3, 0xab00u) == 0);
#endif
        }
        CHECK(ev.waitForClose());
    }
#if XMETAL_VSC
    // 2. NativeBinning VS state dedup + VSC Result::Overflow auto-retry.
    {
        struct VscRetryChannel final : Channel {
            HostChannel host;
            unsigned submits = 0;
            bool injectOverflow = true;
            bool sawDirectRetry = false;
            explicit VscRetryChannel(Events &e) : host(e) {
                host.device.va_size = 256u << 20;
                host.params.max_bo_bytes = 64u << 20;
            }
            IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
            IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
            IOReturn close() override { return host.close(); }
            IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
                if (method == NativeAdrenoMethodWaitFence) {
                    const auto &ib = host.batch.buffers[0];
                    const auto *words = static_cast<const uint32_t *>(host.bo(ib.handle).data);
                    const size_t cnt = ib.bytes / 4;
                    uint64_t scratch = 0;
                    bool hasCondWrite = false;
                    for (size_t i = 0; i < cnt; ) {
                        const uint32_t h = words[i];
                        const uint32_t type = h >> 28;
                        if (type == 4) i += 1 + (h & 0x7fu);
                        else if (type == 7) {
                            const uint32_t op = (h >> 16) & 0x7fu;
                            const uint32_t len = h & 0x3fffu;
                            if (op == 0x56u && len == 9u && !scratch) scratch = words[i + 8] | (uint64_t(words[i + 9]) << 32);
                            if (op == 0x45u) hasCondWrite = true;
                            i += 1 + len;
                        } else break;
                    }
                    if (injectOverflow && hasCondWrite && scratch) {
                        injectOverflow = false;
                        xmetal::a8xx::vsc::Storage st{};
                        CHECK(xmetal::a8xx::vsc::storage({}, host.params.max_bo_bytes, st));
                        auto *mem = reinterpret_cast<uint32_t *>(host.translate(scratch, st.allocation, 3));
                        mem[st.drawFeedback / 4] = st.pitch.draw;
                    } else if (!hasCondWrite) {
                        sawDirectRetry = true;
                    }
                    ++submits;
                    ++host.events.waits;
                    host.busy = false;
                    return kIOReturnSuccess;
                }
                return host.call(method, in, n, out, m);
            }
        };
        Events ev;
        @autoreleasepool {
            auto ch = std::make_unique<VscRetryChannel>(ev);
            auto *wire = ch.get();
            std::shared_ptr<Session> s;
            CHECK(!Session::open(std::move(ch), s));
            auto d = [[xMetalDevice alloc] initWithSession:s];
            auto q = [d newCommandQueue];
            NSError *err = nil;
            auto lib = [d newLibraryWithFile:file error:&err];
            CHECK(lib && !err);
            auto vsFn = [lib newFunctionWithName:@"panel32"];
            auto fsFn = [lib newFunctionWithName:@"border32"];
            auto pso = [d newRenderPipelineStateWithDescriptor:pipeline() vertexFunction:vsFn fragmentFunction:fsFn error:&err];
            CHECK(pso && !err);
            auto makeTex = [&](MTLPixelFormat fmt, NSUInteger w, NSUInteger h, bool write) {
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead | (write ? MTLTextureUsageRenderTarget : 0);
                return [d newTextureWithDescriptor:td];
            };
            auto primary = makeTex(MTLPixelFormatBGRA8Unorm, 3072, 4096, true);
            auto secondary = makeTex(MTLPixelFormatRGBA8Unorm, 3072, 4096, true);
            auto source = makeTex(MTLPixelFormatRGBA8Unorm, 33, 29, false);
            auto vbo = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
            auto ubo = [d newBufferWithLength:128 options:MTLResourceStorageModeShared];
            auto sampler = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = primary;
            rp.secondaryColorTexture = secondary;
            // An isolated pass that clears both targets is replayable.
            rp.loadAction = rp.secondaryLoadAction = MTLLoadActionClear;
            rp.storeAction = rp.secondaryStoreAction = MTLStoreActionStore;
            rp.executionMode = xMetalRenderModeGmem;
            float rect[4] = {-1, -1, 1, 1};
            float bounds[8] = {0, 0, 1, 1, 0, 0, 0, 0};
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vbo offset:0 atIndex:0];
            [enc setVertexBuffer:ubo offset:0 atIndex:2];
            [enc setVertexBytes:rect length:sizeof(rect) atIndex:3];
            [enc setFragmentTexture:source atIndex:3];
            [enc setFragmentSamplerState:sampler atIndex:0];
            [enc setFragmentBytes:bounds length:sizeof(bounds) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            CHECK(wire->sawDirectRetry && wire->submits == 2);
            CHECK(s->binnedFence() == 0);
        }
        CHECK(ev.waitForClose());
    }
#endif
    std::puts("PASS Wave-2 emitPrologue byte-identity and VSC overflow auto-retry checks");
}
}

static void testPrimitiveListTails()
{
    namespace draw = sm8850gpu::draw;
    namespace tg = sm8850gpu::draw::transformed;
    using P = draw::Primitive;
    CHECK(!tg::validCount(P::Triangles, 2) && !tg::validCount(P::Lines, 1));
    CHECK(!tg::validCount(P::TriangleStrip, 2) && !tg::validCount(P::LineStrip, 1));
    // VectorKit on PLK110 submits 256 vertices for a triangle list.
    for (auto primitive : {P::Triangles, P::Lines}) {
        for (uint32_t n : {255u, 256u, 257u}) {
            CHECK(tg::validCount(primitive, n));
            for (uint32_t width : {0u, 2u, 4u}) {
                tg::IndexBuffer indices{};
                indices.width = width;
                tg::Pass pass{};
                pass.primitive = primitive;
                pass.vertexCount = n;
                if (width) pass.indices = &indices;
                draw::Commands packet{};
                draw::detail::Writer w{packet};
                tg::implementation::emitDraw(w, pass);
                CHECK(!w.failed && packet.words == (width ? 8u : 4u));
                CHECK(packet.commands[3] == n && (!width || packet.commands[7] == n));
            }
        }
    }
}

int main(int argc, char **argv)
{
    if (argc != 2 && argc != 3) return 2;
    testPrimitiveListTails();
    @autoreleasepool {
        auto check = [&](unsigned index, NSString *vs, NSString *fs, bool half = false, bool moved = false) {
            Events a, b;
            @autoreleasepool { run([NSString stringWithUTF8String:argv[index]], vs, fs, half, moved, a, b); }
            CHECK(a.waitForClose());
            CHECK(b.waitForClose());
            CHECK(a.closes == 1 && b.closes == 1);
            CHECK(a.allocations == a.frees && a.maps == a.unmaps);
            CHECK(b.allocations == b.frees && b.maps == b.unmaps);
        };
        check(1, @"panel32", @"border32");
        check(1, @"panelDirect", @"border32");
        check(1, @"panel16", @"border16", true);
        check(1, @"panel16", @"movedSlots", true, true);
        testOptionalNullTexture([NSString stringWithUTF8String:argv[1]]);
        testCrossEngineVertexBarrier([NSString stringWithUTF8String:argv[1]]);
        testEmitPrologueAndVscChecks([NSString stringWithUTF8String:argv[1]]);
        if (argc == 3) for (NSString *suffix in @[@"lpf", @"lph"])
            for (NSString *name in @[@"std_vert1_", @"std_vert2_"])
                check(2, [name stringByAppendingString:suffix],
                      [@"axial_shading_frag_" stringByAppendingString:suffix], [suffix isEqualToString:@"lph"]);
    }
    std::puts("Host command transport only. No Adreno execution.");
}
