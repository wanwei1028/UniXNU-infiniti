// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include <algorithm>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
// Decode the real staged descriptors while the live session still owns
// everything. No shader execution, writes to the target or fake pixel oracle.
struct Inspect final : Channel {
    HostChannel host;
    uint64_t addresses[3]{};
    uint32_t sampledPitch[2]{};
    uint32_t n = 0, fmt = 0, pitch = 0, layer = 0, groupWidth = 0;
    bool timeout = false;
    explicit Inspect(Events &e) : host(e) {}
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    uint64_t mapping(void *ptr)
    {
        for (const auto &item : host.bos)
            if (item.second.data == ptr) return item.second.va;
        std::abort();
    }
    IOReturn call(uint32_t method, const void *in, size_t len, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,len,out,bytes);
        NativeAdrenoAbiWaitFence req{};
        CHECK(host.busy && in && len == sizeof(req) && !bytes && !out);
        std::memcpy(&req,in,len);
        CHECK(req.fence == host.events.submissions && req.timeout_ns >= 1000);
        auto &ib = host.ib;
        const auto &code = host.program(ib, 0xa9b3), &descs = host.bo(ib.handle - 1);
        const auto &cmd = host.bo(ib.handle);
        CHECK(!code.leased && !code.mapped && code.permissions == 1);
        for (auto *b : {&descs,&cmd}) CHECK(b->leased && b->mapped && b->permissions == 1);
        CHECK(ib.iova == cmd.va && ib.bytes == (sm8850gpu::context::prefixWords + (groupWidth ? 68 : 84)) * 4);
        const auto *words = static_cast<const uint32_t *>(cmd.data);
        const auto &prefix = sm8850gpu::context::prefix;
        CHECK(std::equal(prefix.begin(), prefix.end(), words));
        const auto *p = static_cast<const uint32_t *>(descs.data);
        auto address = [&](uint32_t slot) {
            return p[slot*16] | (uint64_t(p[slot*16+1] & 0x1ffff) << 32);
        };
        if (groupWidth) {
            CHECK(n == 2 && address(0) == addresses[0]+16 && address(1) == addresses[1]+8);
            CHECK(p[2] == groupWidth * 3 && p[18] == 3);
        } else {
            CHECK(n == 2 || n == 3);
            for (unsigned i=0; i<n; ++i) {
                const unsigned slot = i+1 == n ? 2 : i;
                auto *view = p + 16 * slot;
                CHECK(address(slot) == addresses[i]);
                CHECK(view[2] == (77u | (26u << 15)) && (view[3] & 0x3ff) == fmt);
                const bool linear = slot < 2 && sampledPitch[slot];
                const auto row = linear ? sampledPitch[slot] : pitch;
                const auto stride = linear ? (row * 28 + 4095) & ~4095u : layer;
                CHECK((view[6] & 0xffffff) == row * 8 && view[7] == stride / 4096);
                CHECK(host.translate(address(slot), linear ? row * 26 : stride, 3));
            }
            if (n == 2) CHECK(std::all_of(p+16,p+32,[](uint32_t w){return w == 0;}));
        }
        ++host.events.waits;
        if (timeout) return kIOReturnTimeout;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *open(Events &e, Inspect *&capture)
{
    auto ch = std::make_unique<Inspect>(e);
    capture = ch.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(ch),session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}
xMetalLibrary *library(xMetalDevice *device, NSString *folder, NSString *name)
{
    auto data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
    CHECK(data.length);
    auto region = dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *err = nil;
    auto lib = [device newLibraryWithData:region error:&err];
    CHECK(lib && !err);
    return lib;
}
xMetalComputePipelineState *pipeline(xMetalLibrary *lib, NSString *name)
{
    NSError *err = nil;
    auto p = [lib.device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
    if (!p) std::fprintf(stderr, "%s %s\n", name.UTF8String,err.localizedDescription.UTF8String);
    CHECK(p && !err && p.threadExecutionWidth == 64);
    return p;
}
xMetalTexture *texture(xMetalDevice *device, MTLPixelFormat format, MTLTextureUsage usage,
                      MTLStorageMode mode = MTLStorageModeShared)
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:77 height:26 mipmapped:NO];
    d.storageMode = mode;
    d.usage = usage;
    auto t = [device newTextureWithDescriptor:d];
    CHECK(t && t.pixelFormat == format && t.usage == usage);
    return t;
}
void submit(xMetalCommandBuffer *cmd, Inspect &capture, bool valid)
{
    auto before = capture.host.events.submissions;
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(capture.host.events.submissions == before + unsigned(valid));
    CHECK(capture.host.events.waits == capture.host.events.submissions);
    CHECK(cmd.submittedFence == (valid ? before+1 : 0));
    if (valid && !capture.timeout) CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted);
    else CHECK(cmd.error && cmd.status == MTLCommandBufferStatusError);
}

void groupTests(xMetalLibrary *lib, Inspect &cap)
{
    auto device = lib.device;
    auto q = [device newCommandQueue];
    for (NSString *name in @[@"andHalf",@"prodQuarter",@"xorWide",@"orFull",@"reorderedSum"]) @autoreleasepool {
        const bool alt = [name isEqualToString:@"reorderedSum"];
        const uint32_t width = [name isEqualToString:@"xorWide"] ? 128 :
                               [name isEqualToString:@"orFull"] ? 256 :
                               [name isEqualToString:@"andHalf"] ? 32 : 64;
        auto p = pipeline(lib,name);
        CHECK(p.maxTotalThreadsPerThreadgroup == width && p.staticThreadgroupMemoryLength == width * 4);
        cap.groupWidth = width;
        cap.n = 2;
        for (unsigned i=0; i<6; ++i) @autoreleasepool {
            auto src = [device newBufferWithLength:16+3*width*4-(i==2) options:0];
            auto dst = [device newBufferWithLength:8+12-(i==3) options:0];
            CHECK(src && dst);
            cap.addresses[0] = cap.mapping(src.contents);
            cap.addresses[1] = cap.mapping(dst.contents);
            auto cmd = [q commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:p];
            [enc setBuffer:src offset:16 atIndex:i==1?0:alt?2:6];
            [enc setBuffer:dst offset:8 atIndex:alt?17:4];
            if (i==4) [enc setBuffer:src offset:0 atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(width-(i==5),1,1)];
            [enc setBuffer:nil offset:0 atIndex:alt?2:6];
            [enc endEncoding];
            submit(cmd,cap,i==0);
        }
    }
    cap.groupWidth = 0;
}

void linearInputs(xMetalLibrary *matrix, xMetalLibrary *probe, Inspect &cap)
{
    auto device = matrix.device;
    auto q = [device newCommandQueue];
    for (NSString *name in @[@"copyPixels", @"blendPixels", @"probeChannels"]) {
        const bool blend = [name isEqualToString:@"blendPixels"], sparse = [name isEqualToString:@"probeChannels"];
        auto p = pipeline(sparse ? probe : matrix, name);
        for (auto f : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float}) {
            const bool wide = f == MTLPixelFormatRGBA32Float;
            cap.n = blend ? 3 : 2;
            cap.fmt = wide ? 130 : f == MTLPixelFormatBGRA8Unorm ? 304 : 48;
            cap.pitch = wide ? 1280 : 320;
            cap.layer = (cap.pitch * 28 + 4095) & ~4095u;
            enum { Offset, Borrowed, ZeroOffset, Write, Alias };
            for (unsigned trial = 0; trial <= (blend ? Alias : Write); ++trial) @autoreleasepool {
                auto cmd = trial == Borrowed ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
                auto enc = [cmd computeCommandEncoder];
                [enc setComputePipelineState:p];
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:77 height:26 mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead;
                xMetalTexture *sources[2]{};
                for (unsigned i = 0; i < cap.n - 1; ++i) {
                    // At zero offset a wider source pitch still ends before the
                    // padded layer boundary. The output keeps its own pitch.
                    const NSUInteger offset = trial == ZeroOffset ? 0 : 384 + 64 * i;
                    const NSUInteger row = trial == ZeroOffset ? (wide ? 1536 : 448) : cap.pitch;
                    const NSUInteger bytes = row * td.height;
                    auto b = [device newBufferWithLength:offset + bytes options:0];
                    auto t = [b newTextureWithDescriptor:td offset:offset bytesPerRow:row];
                    CHECK(t && t.buffer == b && b.allocatedSize - offset < ((row * 28 + 4095) & ~4095ul));
                    sources[i] = trial == Borrowed ? [t newTextureViewWithPixelFormat:f] : t;
                    CHECK(sources[i] && sources[i].bufferOffset == offset);
                    cap.addresses[i] = cap.mapping(b.contents) + offset;
                    cap.sampledPitch[i] = uint32_t(row);
                    // A different wrapper over the first allocation still aliases it.
                    if (trial == Alias && i) sources[i] = [sources[0] newTextureViewWithPixelFormat:f];
                    [enc setTexture:sources[i] atIndex:sparse ? 3 : i];
                }
                auto dst = texture(device, f, MTLTextureUsageShaderWrite);
                cap.addresses[cap.n-1] = cap.mapping(dst.backing->contents());
                [enc setTexture:trial == Write ? sources[0] : dst atIndex:sparse ? 7 : cap.n - 1];
                [enc dispatchThreads:MTLSizeMake(72,24,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [enc endEncoding];
                submit(cmd, cap, trial < Write);
                for (unsigned i = 0; i < cap.n - 1; ++i) CHECK(sources[i].backing);
                CHECK(dst.backing);
            }
        }
    }
    cap.sampledPitch[0] = cap.sampledPitch[1] = 0;
    std::puts("PASS 27 buffer sampler dispatches including zero offsets and distinct pitches, 12 write/alias rejections");

    auto p = pipeline(matrix,@"copyPixels");
    for (auto f : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm}) @autoreleasepool {
        cap.n = 2;
        cap.fmt = f == MTLPixelFormatBGRA8Unorm ? 304 : 48;
        cap.pitch = 320;
        cap.layer = (cap.pitch*28 + 4095) & ~4095u;
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:77 height:26 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        auto a = [device newBufferWithLength:cap.pitch*td.height options:0];
        auto b = [device newBufferWithLength:cap.pitch*td.height options:0];
        auto src = [a newTextureWithDescriptor:td offset:0 bytesPerRow:cap.pitch];
        auto dst = [b newTextureWithDescriptor:td offset:0 bytesPerRow:cap.pitch];
        auto alias = [src newTextureViewWithPixelFormat:f];
        CHECK(src && dst && alias && [alias buffer]==a && [dst buffer]==b);
        cap.addresses[0] = cap.mapping(a.contents);
        cap.addresses[1] = cap.mapping(b.contents);
        for (bool overlap : {true,false}) {
            auto cmd = [q commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:p];
            [enc setTexture:src atIndex:0];
            [enc setTexture:overlap ? alias : dst atIndex:1];
            [enc dispatchThreads:MTLSizeMake(72,24,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            submit(cmd,cap,!overlap);
        }
    }
    std::puts("PASS BGRA8 and RGBA8 whole-buffer sampler and storage descriptors, two alias rejections");
}

void textureTests(xMetalLibrary *matrix, xMetalLibrary *probe, Inspect &cap, xMetalDevice *peer)
{
    linearInputs(matrix, probe, cap);
    auto device = matrix.device;
    auto q = [device newCommandQueue];
    for (NSString *name in @[@"copyPixels",@"blendPixels",@"probeChannels"]) {
        const bool blend = [name isEqualToString:@"blendPixels"], sparse = [name isEqualToString:@"probeChannels"];
        auto p = pipeline(sparse ? probe : matrix,name);
        CHECK(p.maxTotalThreadsPerThreadgroup == 64 && !p.staticThreadgroupMemoryLength);
        for (auto format : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA32Float}) {
            const bool wide = format == MTLPixelFormatRGBA32Float;
            cap.n = blend ? 3 : 2;
            cap.fmt = wide ? 130 : format == MTLPixelFormatBGRA8Unorm ? 304 : 48;
            cap.pitch = wide ? 1280 : 320;
            cap.layer = (cap.pitch * 28 + 4095) & ~4095u;
            for (unsigned i=0; i<(wide ? 17u : 18u); ++i) @autoreleasepool {
                auto cmd = [q commandBuffer];
                @autoreleasepool {
                    auto a = i==17 ? texture(device,format,MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                            MTLStorageModePrivate) :
                        texture(i==1 ? peer : device,format,i==2 ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead);
                    auto b = blend ? texture(device,format,MTLTextureUsageShaderRead) : nil;
                    auto c = texture(device,i==3 ? (wide ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRGBA32Float) :
                                     format,i==4 ? MTLTextureUsageShaderRead : MTLTextureUsageShaderWrite);
                    if (i==17) CHECK(!a.backing->contents());
                    else CHECK(a.bytesPerRow == cap.pitch && a.backing->length() == cap.layer);
                    if (!i || i==16) {
                        cap.addresses[0] = cap.mapping(a.backing->contents());
                        if (b) cap.addresses[1] = cap.mapping(b.backing->contents());
                        cap.addresses[cap.n-1] = cap.mapping(c.backing->contents());
                    }
                    auto e = [cmd computeCommandEncoder];
                    [e setComputePipelineState:p];
                    if (i!=5) [e setTexture:a atIndex:sparse?3:0];
                    if (blend) [e setTexture:b atIndex:1];
                    [e setTexture:i==6?a:c atIndex:sparse?7:blend?2:1];
                    if (i==7) [e setTexture:a atIndex:31];
                    if (i==8) [e setTexture:a atIndex:32];
                    if (i==9) [e setBuffer:[device newBufferWithLength:16 options:0] offset:0 atIndex:0];
                    auto shape = MTLSizeMake(i==10 ? 16 : 8,8,1);
                    if (i==16 || i==11)
                        [e dispatchThreads:MTLSizeMake(i==11?71:72,24,1) threadsPerThreadgroup:shape];
                    else
                        [e dispatchThreadgroups:MTLSizeMake(i==12?0:i==13?10:9,i==14?4:3,i==15?2:1)
                            threadsPerThreadgroup:shape];
                    [e setTexture:nil atIndex:sparse?3:0];
                    [e endEncoding];
                }
                submit(cmd,cap,i==0 || i==16);
            }
        }
    }
    auto p = pipeline(matrix,@"copyPixels");
    auto a = texture(device,MTLPixelFormatRGBA8Unorm,MTLTextureUsageShaderRead);
    auto c = texture(device,MTLPixelFormatRGBA8Unorm,MTLTextureUsageShaderWrite);
    cap.addresses[0] = cap.mapping(a.backing->contents());
    cap.addresses[1] = cap.mapping(c.backing->contents());
    cap.n = 2; cap.fmt = 48; cap.pitch = 320; cap.layer = 12288; cap.timeout = true;
    for (unsigned i=0; i<2; ++i) {
        auto cmd = [q commandBuffer];
        auto enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:p];
        [enc setTexture:a atIndex:0];
        [enc setTexture:c atIndex:1];
        [enc dispatchThreads:MTLSizeMake(72,24,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [enc endEncoding];
        submit(cmd,cap,!i);
    }
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    static Events e, f;
    @autoreleasepool {
        Inspect *wire, *peer;
        auto device = open(e,wire), other = open(f,peer);
        auto path = [NSString stringWithUTF8String:argv[1]];
        groupTests(library(device,path,@"Groups.metallib"),*wire);
        textureTests(library(device,path,@"matrix.metallib"),library(device,path,@"channelProbe.metallib"),
                     *wire, other);
        CHECK(e.submissions==53 && e.waits==53 && !f.submissions);
    }
    std::puts("PASS 5 reduction and 18 texture captures, 166 rejections including private RT, timeout and queue isolation");
}
