// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include "PrivateSample.hpp"
#include <algorithm>
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
// Check the command bytes and all live mappings during the fence wait.
// HostChannel cannot draw or produce a reference image.
struct Inspect final : Channel {
    HostChannel host;
    PrivateSample image;
    unsigned source = 0, output = 0, width = 0, height = 0, pitch = 0;
    unsigned offset = 0;
    bool swap = false, integer = false, armed = false, blitSuffix = false;
    uint64_t vs = 0, fs = 0;
    explicit Inspect(Events &events) : host(events)
    {
        host.device.va_size = 96u << 20;
        host.params.max_bo_bytes = 16u << 20;
        host.allowBatch = true;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { return host.close(); }

    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
        if (image.clearing) return image.verifyStore(host);
        if (blitSuffix && !armed) {
            CHECK(host.busy && host.batch.buffer_count == 1);
            NativeAdrenoAbiWaitFence req{};
            CHECK(in && n == sizeof(req) && !out && !bytes);
            std::memcpy(&req, in, n);
            CHECK(req.fence == host.events.submissions && req.timeout_ns >= 1000);
            host.replay(host.batch.buffers[0]);
            blitSuffix = host.busy = false;
            ++host.events.waits;
            return kIOReturnSuccess;
        }
        if (image.batched) CHECK(!image.verifyStore(host));
        CHECK(armed && host.busy && host.batch.buffer_count == 1u+image.batched);
        NativeAdrenoAbiWaitFence req{};
        CHECK(in && n == sizeof(req) && !out && !bytes);
        std::memcpy(&req, in, n);
        CHECK(req.fence == host.events.submissions && req.timeout_ns >= 1000);
        auto &ib = host.batch.buffers[image.batched];
        auto &v = host.program(ib, 0xa81b), &f = host.program(ib, 0xa982);
        if (!vs) { vs = v.va; fs = f.va; }
        CHECK(v.va == vs && f.va == fs && vs != fs);
        auto &cmd = host.bo(ib.handle), &src = host.bo(source), &rt = host.bo(output);
        CHECK(cmd.va == ib.iova && cmd.permissions == 1 && cmd.mapped && cmd.leased);
        CHECK(ib.bytes == (sm8850gpu::context::prefixWords + 469) * 4 && ib.bytes <= cmd.bytes);
        CHECK(src.va != rt.va && src.permissions == 3 && rt.permissions == 3);
        const auto p = static_cast<const uint32_t *>(cmd.data), body = p + sm8850gpu::context::prefixWords, end = p + ib.bytes / 4;
        auto reg = [&](uint32_t addr) {
            const uint32_t header = 0x40000000u | (uint32_t(!__builtin_parity(addr)) << 27) | (addr << 8) | 2u;
            const auto q = std::find(body, end, header);
            CHECK(end - q >= 3);
            return q[1] | uint64_t(q[2]) << 32;
        };
        const uint64_t table = reg(0xa9e4);
        CHECK(table && reg(0xa9e0) == table + 64);
        auto packet = [&](uint64_t va, uint32_t flags) {
            uint32_t ref[] = {flags, uint32_t(va), uint32_t(va >> 32)};
            CHECK(std::search(p, end, std::begin(ref), std::end(ref)) != end);
        };
        packet(table + 64, 0x520000);
        packet(table, 0x524000);
        const uint32_t dst[] = {uint32_t(rt.va), uint32_t(rt.va >> 32), 0};
        CHECK(std::search(p, end, std::begin(dst), std::end(dst)) != end);
        bool seen = false;
        for (const auto &[handle, b] : host.bos) if (b.va == table) {
            CHECK(handle != ib.handle && b.mapped && b.leased && b.permissions == 1 && b.bytes >= 80);
            std::array<uint32_t,20> ref{};
            ref[0] = uint32_t(src.va+offset);
            ref[1] = uint32_t((src.va+offset) >> 32) | 0x120000;
            ref[2] = width | (height << 15);
            ref[3] = integer ? 0x158c46u : 48u | (swap ? 256u : 0u) | (3u << 10) | (4u << 13) | (5u << 16) | (6u << 19);
            ref[6] = pitch * 8;
            ref[7] = uint32_t((uint64_t(pitch) * height + 4095) >> 12);
            if (image.source) {
                CHECK(source == image.source && !src.mapped && !src.leased);
                std::copy(image.view.sampled.begin(), image.view.sampled.end(), ref.begin());
            }
            ref[16] = 0x1242;
            ref[17] = 0x80000000;
            CHECK(!std::memcmp(b.data, ref.data(), sizeof(ref)));
            seen = true;
        }
        CHECK(seen);
        armed = host.busy = false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};

xMetalDevice *openDevice(Events &ev, Inspect *&trace)
{
    auto ch = std::make_unique<Inspect>(ev);
    trace = ch.get();
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch), s));
    return [[xMetalDevice alloc] initWithSession:std::move(s)];
}

void run(NSString *file, NSString *name, NSUInteger tex, NSUInteger buf, bool stock,
         Events &ev, Events &other, unsigned caWidth, unsigned caHeight)
{
    Inspect *trace = nullptr, *foreign = nullptr;
    auto d = openDevice(ev, trace), peer = openDevice(other, foreign);
    auto q = [d newCommandQueue];
    NSError *err = nil;
    auto lib = [d newLibraryWithFile:file error:&err];
    CHECK(q && lib && !err);
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto v = [lib newFunctionWithName:stock ? @"read_surf_vert" : @"canvas"];
    auto f = [lib newFunctionWithName:name];
    CHECK(v && f);
    auto state = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
    if (err) std::fprintf(stderr, "%s\n", err.description.UTF8String);
    CHECK(state && !err);
    const bool ca = caWidth && caHeight;
    const unsigned w = ca ? caWidth : stock ? 1272 : 65;
    const unsigned h = ca ? caHeight : stock ? 2772 : 17;
    const bool integer = [name isEqualToString:@"read_surf_frag_rg_uint"];
    const auto format = integer ? MTLPixelFormatRG16Uint : stock ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    auto make = [&](xMetalDevice *device, unsigned width, unsigned height, MTLTextureUsage usage, MTLPixelFormat pixel) {
        auto t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixel width:width height:height mipmapped:NO];
        t.usage = usage;
        t.storageMode = MTLStorageModeShared;
        return [device newTextureWithDescriptor:t];
    };
    auto rt = make(d,w,h,MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,MTLPixelFormatBGRA8Unorm);
    trace->output = ev.allocations;
    auto src = make(d,w,h,MTLTextureUsageShaderRead,format);
    trace->source = ev.allocations;
    trace->width = w;
    trace->height = h;
    trace->pitch = (4 * w + 63) & ~63u;
    trace->swap = stock;
    trace->integer = integer;
    auto mismatch = make(d,w,h,MTLTextureUsageShaderRead,integer ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRG16Uint);
    auto shortX = make(d,w-1,h,MTLTextureUsageShaderRead,format);
    auto shortY = make(d,w,h-1,MTLTextureUsageShaderRead,format);
    auto write = make(d,1,1,MTLTextureUsageShaderWrite,MTLPixelFormatRGBA8Unorm);
    auto alien = make(peer,1,1,MTLTextureUsageShaderRead,format);
    auto level = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
    auto wrong = [peer newBufferWithLength:16 options:MTLResourceStorageModeShared];
    CHECK(rt && src && mismatch && shortX && shortY && alien && write && level && wrong);
    auto pass = [xMetalRenderPassDescriptor new];
    pass.colorTexture = rt;
    pass.loadAction = MTLLoadActionLoad;
    pass.storeAction = MTLStoreActionStore;
    for (unsigned mode = 0; mode < 30; ++mode) @autoreleasepool {
        if (integer && mode>=24 && mode<=27) continue;
        if (mode == 24) {
            src = trace->image.render(trace->host,d,q,true,ca ? w : std::max(w,256u),
                                      ca ? h : std::max(h,128u),ca);
            trace->source = trace->image.source;
        } else if (mode==28) {
            trace->image={};
            trace->offset=4096;
            auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
            t.storageMode=MTLStorageModeShared;
            t.usage=MTLTextureUsageShaderRead;
            const size_t bytes=(size_t(trace->pitch)*((h+3)&~3u)+4095)&~size_t(4095);
            auto b=[d newBufferWithLength:bytes+trace->offset options:MTLResourceStorageModeShared];
            src=[b newLinearTextureWithDescriptor:t offset:trace->offset bytesPerRow:trace->pitch bytesPerImage:bytes];
            CHECK(src && src.buffer==b && src.bufferOffset==trace->offset);
            trace->source=ev.allocations;
        }
        pass.colorTexture = mode == 25 ? src : rt;
        const bool blitAfter = mode == 23;
        bool ok = mode < 3 || blitAfter || mode == 24 || mode == 26 || mode == 27 || mode == 28;
        const bool split = mode == 27;
        auto cmd = [q commandBuffer];
        trace->image.batched = mode == 26;
        if (trace->image.batched || split) {
            trace->image.clear(cmd,src,split);
            if (split) trace->image.clearing = true;
        }
        auto fill = [&] {
            auto e = [cmd blitCommandEncoder];
            [e fillBuffer:level range:NSMakeRange(0,16) value:0];
            [e endEncoding];
        };
        if (mode == 22) fill();
        auto e = [cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(e);
        [e setRenderPipelineState:state];
        uint32_t zero = mode == 7 ? 1 : 0;
        auto words = static_cast<uint32_t *>(level.contents);
        std::fill_n(words, 4, 1u);
        if (mode != 3) [e setFragmentTexture:src atIndex:tex];
        if (mode != 4) [e setFragmentBytes:&zero length:4 atIndex:buf];
        zero = 1;
        switch (mode) {
            case 1: case 8: case 22: case 23:
                [e setFragmentBuffer:level offset:4 atIndex:buf];
                [e setFragmentBufferOffset:12 atIndex:buf];
                break;
            case 2:
                [e setFragmentBuffer:level offset:0 atIndex:buf];
                zero = 0;
                [e setFragmentBytes:&zero length:4 atIndex:buf];
                break;
            case 5: [e setFragmentTexture:nil atIndex:tex]; break;
            case 6: [e setFragmentBuffer:nil offset:0 atIndex:buf]; break;
            case 9: [e setFragmentTexture:shortX atIndex:tex]; break;
            case 10: [e setFragmentTexture:shortY atIndex:tex]; break;
            case 11: [e setFragmentTexture:rt atIndex:tex]; break;
            case 12: [e setFragmentTexture:write atIndex:tex]; break;
            case 13: [e setFragmentTexture:alien atIndex:tex]; break;
            case 14: [e setFragmentBuffer:wrong offset:0 atIndex:buf]; break;
            case 15: [e setFragmentBuffer:level offset:1 atIndex:buf]; break;
            case 16: [e setFragmentBuffer:level offset:16 atIndex:buf]; break;
            case 17: [e setFragmentBufferOffset:0 atIndex:buf]; break;
            case 18: [e setFragmentBytes:&zero length:3 atIndex:buf]; break;
            case 19: [e setFragmentBytes:&zero length:4 atIndex:31]; break;
            case 20: [e setFragmentTexture:src atIndex:32]; break;
            case 21: [e setFragmentBuffer:level offset:NSUIntegerMax-3 atIndex:buf]; break;
            case 29: [e setFragmentTexture:mismatch atIndex:tex]; break;
        }
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        // A later rebind must not mutate the recorded draw.
        [e setFragmentTexture:nil atIndex:tex];
        [e setFragmentBuffer:nil offset:0 atIndex:buf];
        [e endEncoding];
        if (mode == 23) fill();
        words[3] = mode == 8 ? 1 : 0;
        unsigned submits = ev.submissions, allocs = ev.allocations;
        trace->armed = ok;
        trace->blitSuffix = blitAfter;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (ok && cmd.error) std::fprintf(stderr, "%s\n", cmd.error.description.UTF8String);
        CHECK(!trace->armed && !trace->blitSuffix && !trace->image.clearing &&
              ev.submissions == submits + unsigned(ok) + unsigned(split) + unsigned(blitAfter));
        if (ok) {
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
            CHECK(ev.allocations == allocs + 2 + trace->image.batched + split + (blitAfter ? 2u : 0u));
            if (blitAfter) CHECK(words[0] == 0 && words[3] == 0);
        } else {
            CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
        }
    }
    CHECK(ev.submissions == (integer ? 6u : 11u) && ev.waits == ev.submissions && !other.submissions);
    if (ca) std::printf("PASS CA BGRA8 usage 0x10005 %ux%u STORE and read_surf_frag\n",w,h);
    std::printf("PASS %s %s\n",name.UTF8String,integer ? "5 RG16Uint draws (incl. Draw->Blit barrier), linear +4096 read, 21 rejections" :
                "8 draws (incl. Draw->Blit barrier), private STORE, linear +4096 read, 2 IBs on 1 fence, split partial clear, 22 rejections");
}
}

int main(int argc, char **argv)
{
    if (argc != 2 && argc != 3) return 2;
    @autoreleasepool {
        auto check = [&](int index, NSString *name, unsigned tex, unsigned buf,
                         unsigned caWidth = 0, unsigned caHeight = 0) {
            Events a, b;
            @autoreleasepool { run([NSString stringWithUTF8String:argv[index]],name,tex,buf,index==2,a,b,caWidth,caHeight); }
            CHECK(a.waitForClose());
            CHECK(b.waitForClose());
            CHECK(a.closes == 1 && b.closes == 1);
            CHECK(a.allocations == a.frees && a.maps == a.unmaps);
            CHECK(b.allocations == b.frees && b.maps == b.unmaps);
        };
        check(1, @"texelAtPixel",0,0);
        check(1, @"texelAtRebound",23,7);
        check(1, @"texelAtFull",13,3);
        check(1, @"limitSlots",31,30);
        check(1, @"sameIndex",5,5);
        if (argc == 3) {
            check(2, @"read_surf_frag",0,0);
            check(2, @"read_surf_frag_rg_uint",0,0);
            // Real compositor targets used during app dismissal and Control Center.
            for (unsigned w : {128u,576u})
                for (unsigned h : {128u,w == 128 ? 64u : 192u})
                    check(2, @"read_surf_frag",0,0,w,h);
        }
    }
    std::puts("Host submission tests only. No A840 pixel execution.");
}
