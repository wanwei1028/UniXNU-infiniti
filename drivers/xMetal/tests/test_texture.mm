// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal.h"
#import "../TextureReadback.hpp"
#import "HostChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (TextureTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

static xMetalDevice *device(Events &e, HostChannel *&wire)
{
    auto channel = std::make_unique<HostChannel>(e);
    wire = channel.get();
    wire->params.max_bo_bytes = 2 << 20;
    wire->device.va_size = 8 << 20;
    std::shared_ptr<Session> core;
    CHECK(Session::open(std::move(channel), core) == kIOReturnSuccess);
    return [[xMetalDevice alloc] initWithSession:std::move(core)];
}

static MTLTextureDescriptor *descriptor(NSUInteger width = 8, NSUInteger height = 4)
{
    auto *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                  width:width height:height mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageUnknown;
    return d;
}

static void resources()
{
    static Events e;
    HostChannel *wire;
    xMetalDevice *d = device(e, wire);
    CHECK(d.registryID == wire->entry && [d.name containsString:@"44050a31"]);
    CHECK(!d.currentAllocatedSize);
    MTLTextureDescriptor *desc = descriptor();
    desc.hazardTrackingMode = MTLHazardTrackingModeTracked;
    xMetalTexture *t = [d newTextureWithDescriptor:desc];
    CHECK(t && t.device == d && t.textureType == MTLTextureType2D);
    CHECK(t.allocatedSize == 4096 && d.currentAllocatedSize == t.allocatedSize);
    desc.width = 99;
    desc.pixelFormat = MTLPixelFormatBGRA8Unorm;
    CHECK(t.width == 8 && t.height == 4 && t.depth == 1 && t.arrayLength == 1);
    CHECK(t.mipmapLevelCount == 1 && t.sampleCount == 1 && t.pixelFormat == MTLPixelFormatRGBA8Unorm);
    CHECK(t.usage == MTLTextureUsageUnknown && t.storageMode == MTLStorageModeShared);
    CHECK(t.cpuCacheMode == MTLCPUCacheModeDefaultCache && t.hazardTrackingMode == MTLHazardTrackingModeTracked);
    CHECK(t.resourceOptions == (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked));
    CHECK(![t respondsToSelector:@selector(contents)] && e.allocations == 1);

    auto reject = [&](auto modify) {
        auto *bad = descriptor();
        modify(bad);
        CHECK(![d newTextureWithDescriptor:bad] && e.allocations == 1);
    };
    reject([](auto *x) { x.width = 0; });
    reject([](auto *x) { x.height = 0; });
    reject([](auto *x) { x.width = NSUIntegerMax; });
    reject([](auto *x) { x.height = NSUIntegerMax; });
    reject([&](auto *x) { x.width = d.maxBufferLength / 4; x.height = 2; });
    reject([](auto *x) { x.textureType = MTLTextureType3D; });
    reject([](auto *x) { x.depth = 2; });
    reject([](auto *x) { x.sampleCount = 4; });
    reject([](auto *x) { x.mipmapLevelCount = 2; });
    reject([](auto *x) { x.arrayLength = 2; });
    reject([](auto *x) { x.pixelFormat = MTLPixelFormatR8Unorm; });
    reject([](auto *x) { x.pixelFormat = MTLPixelFormatBGRA10_XR; });
    reject([](auto *x) { x.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB; x.usage = MTLTextureUsageShaderWrite; });
#if !defined(XMETAL_FDL)
    reject([](auto *x) { x.storageMode = MTLStorageModePrivate; });
#else
    reject([](auto *x) { x.storageMode = MTLStorageModePrivate; x.pixelFormat = MTLPixelFormatBGRA10_XR; });
#endif
    reject([](auto *x) {
        x.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        x.pixelFormat = MTLPixelFormatRGBA32Float;
    });
    reject([](auto *x) { x.usage = MTLTextureUsageRenderTarget; x.width = 16385; });
    reject([](auto *x) { x.usage = MTLTextureUsageRenderTarget; x.height = 16385; });
    reject([](auto *x) { x.usage = MTLTextureUsagePixelFormatView | MTLTextureUsageShaderWrite; });
    reject([](auto *x) { x.usage = MTLTextureUsageShaderWrite; x.width = 16385; });
    reject([](auto *x) { x.usage = MTLTextureUsageRenderTarget; x.pixelFormat = MTLPixelFormatRGBA32Float; });
    reject([](auto *x) { x.compressionType = MTLTextureCompressionTypeLossy; });
    reject([](auto *x) {
        x.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                  MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
    });
    if (@available(macOS 26.0, *))
        reject([](auto *x) { x.placementSparsePageSize = MTLSparsePageSize16; });
    wire->failMap = true;
    CHECK(![d newTextureWithDescriptor:descriptor()] && e.allocations == 2 && e.frees == 1);
    wire->failMap = false;
    CHECK([d newTextureWithDescriptor:descriptor(1024, 512)] && e.allocations == 3);
    auto *r8 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                  width:1101 height:382 mipmapped:NO];
    r8.storageMode = MTLStorageModeShared;
    r8.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    auto *r8Tex = [d newTextureWithDescriptor:r8];
    CHECK(r8Tex && r8Tex.pixelFormat == MTLPixelFormatR8Unorm && r8Tex.width == 1101 &&
          r8Tex.height == 382 && r8Tex.allocatedSize == 442368 && r8Tex.usage == r8.usage);
    for (MTLTextureUsage a8Usage : {MTLTextureUsageRenderTarget, MTLTextureUsageShaderWrite}) {
        auto *a8 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatA8Unorm
                                                                      width:32 height:16 mipmapped:NO];
        a8.storageMode = MTLStorageModeShared;
        a8.usage = a8Usage;
        auto *a8Tex = [d newTextureWithDescriptor:a8];
        CHECK(a8Tex && a8Tex.pixelFormat == MTLPixelFormatA8Unorm && a8Tex.usage == a8Usage);
    }
    {
        auto *wcDesc = descriptor(8, 4);
        wcDesc.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        auto *wcTex = [d newTextureWithDescriptor:wcDesc];
        CHECK(wcTex && wcTex.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              wcTex.hazardTrackingMode == MTLHazardTrackingModeTracked &&
              wcTex.resourceOptions == (MTLResourceStorageModeShared |
                                        MTLResourceCPUCacheModeWriteCombined |
                                        MTLResourceHazardTrackingModeTracked));
        auto *utDesc = descriptor(8, 4);
        utDesc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        auto *utTex = [d newTextureWithDescriptor:utDesc];
        CHECK(utTex && utTex.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              utTex.cpuCacheMode == MTLCPUCacheModeDefaultCache &&
              utTex.resourceOptions == (MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked));
        utDesc.cpuCacheMode = MTLCPUCacheModeWriteCombined;
        auto *wcUtTex = [d newTextureWithDescriptor:utDesc];
        CHECK(wcUtTex && wcUtTex.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              wcUtTex.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              wcUtTex.resourceOptions == (MTLResourceStorageModeShared |
                                          MTLResourceCPUCacheModeWriteCombined |
                                          MTLResourceHazardTrackingModeUntracked));
        std::array<uint32_t, 32> pattern{};
        for (size_t i = 0; i < pattern.size(); ++i) pattern[i] = uint32_t(0x5a000100u + i);
        auto *srcBuf = [d newBufferWithBytes:pattern.data() length:sizeof(pattern)
                                     options:MTLResourceCPUCacheModeWriteCombined | MTLResourceHazardTrackingModeUntracked];
        auto *dstBuf = [d newBufferWithLength:sizeof(pattern) options:MTLResourceStorageModeShared];
        auto *q = [d newCommandQueue];
        auto *cmd = q.commandBuffer;
        auto *blit = cmd.blitCommandEncoder;
        [blit copyFromBuffer:srcBuf sourceOffset:0 sourceBytesPerRow:32 sourceBytesPerImage:0
                  sourceSize:MTLSizeMake(8, 4, 1) toTexture:wcTex destinationSlice:0 destinationLevel:0
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:wcTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(8, 4, 1) toBuffer:dstBuf destinationOffset:0
            destinationBytesPerRow:32 destinationBytesPerImage:0];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status == MTLCommandBufferStatusCompleted &&
              !std::memcmp(dstBuf.contents, pattern.data(), sizeof(pattern)));
    }
#if defined(XMETAL_FDL)
    auto *priv = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                    width:1 height:1 mipmapped:NO];
    priv.storageMode = MTLStorageModePrivate;
    priv.usage = MTLTextureUsageUnknown;
    auto *privTex = [d newTextureWithDescriptor:priv];
    CHECK(privTex && privTex.storageMode == MTLStorageModePrivate && privTex.usage == MTLTextureUsageUnknown);
#endif
}

struct Region {
    NSUInteger slice = 0, level = 0;
    MTLOrigin origin{4, 2, 0};
    MTLSize size{4, 2, 1};
    NSUInteger offset = 8, stride = 24, image = 0;
};

static void encode(xMetalBlitCommandEncoder *b, xMetalTexture *t, xMetalBuffer *buf, Region r, bool upload)
{
    if (upload) {
        [b copyFromBuffer:buf sourceOffset:r.offset sourceBytesPerRow:r.stride sourceBytesPerImage:r.image
               sourceSize:r.size toTexture:t destinationSlice:r.slice destinationLevel:r.level
        destinationOrigin:r.origin];
    } else {
        [b copyFromTexture:t sourceSlice:r.slice sourceLevel:r.level sourceOrigin:r.origin sourceSize:r.size
                  toBuffer:buf destinationOffset:r.offset destinationBytesPerRow:r.stride destinationBytesPerImage:r.image];
    }
}

static void rejection()
{
    static Events e, other;
    HostChannel *wire, *unused;
    xMetalDevice *d = device(e, wire), *foreign = device(other, unused);
    auto *t = [d newTextureWithDescriptor:descriptor()];
    auto *ft = [foreign newTextureWithDescriptor:descriptor()];
    auto *fb = [foreign newBufferWithLength:48 options:0];
    auto *shortBuf = [d newBufferWithLength:47 options:0];
    std::array<uint8_t, 48> guard;
    guard.fill(0x92);
    auto *buf = [d newBufferWithBytes:guard.data() length:guard.size() options:0];
    CHECK(t && ft && fb && buf && shortBuf);
    auto *q = [d newCommandQueue];
    const unsigned count = e.allocations;
    auto reject = [&](auto invalid) {
        auto *cmd = q.commandBuffer;
        auto *b = cmd.blitCommandEncoder;
        [b fillBuffer:buf range:NSMakeRange(4, 4) value:0x37];
        invalid(b);
        encode(b, t, buf, {}, true);
        [b endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence);
        CHECK(cmd.error.code == MTLCommandBufferErrorInvalidResource);
        CHECK(!e.submissions && !e.waits && e.allocations == count && !other.submissions);
        CHECK(!std::memcmp(buf.contents, guard.data(), guard.size()));
    };
    for (bool up : {true, false}) {
        auto region = [&](auto modify) {
            Region r;
            modify(r);
            reject([&](auto *b) { encode(b, t, buf, r, up); });
        };
        region([](Region &r) { r.slice = 1; });
        region([](Region &r) { r.level = 1; });
        region([](Region &r) { r.origin.z = 1; });
        region([](Region &r) { r.origin.x++; });
        region([](Region &r) { r.origin.y++; });
        region([](Region &r) { r.origin.x = NSUIntegerMax; });
        region([](Region &r) { r.origin.y = NSUIntegerMax; });
        region([](Region &r) { r.size.width = 0; });
        region([](Region &r) { r.size.height = 0; });
        region([](Region &r) { r.size.depth = 0; });
        region([](Region &r) { r.size.depth = 2; });
        region([](Region &r) { r.size.width = NSUIntegerMax; });
        region([](Region &r) { r.size.height = NSUIntegerMax; });
        region([](Region &r) { r.offset = 1; });
        region([](Region &r) { r.offset += 4; });
        region([](Region &r) { r.offset = NSUIntegerMax - 3; });
        region([](Region &r) { r.stride = 0; });
        region([](Region &r) { r.stride = 12; });
        region([](Region &r) { r.stride = 17; });
        region([](Region &r) { r.stride = NSUIntegerMax - 3; });
        region([&](Region &r) { r.size.height = 1; r.stride = d.maxBufferLength + 4; });
        region([](Region &r) { r.image = 48; }); // declared plane extends beyond the remaining buffer
        region([](Region &r) { r.image = 36; }); // final row truncated
        region([](Region &r) { r.image = NSUIntegerMax; });
        reject([&](auto *b) { encode(b, t, shortBuf, {}, up); });
        reject([&](auto *b) { encode(b, ft, buf, {}, up); });
        reject([&](auto *b) { encode(b, t, fb, {}, up); });
        reject([&](auto *b) { encode(b, nil, buf, {}, up); });
        reject([&](auto *b) { encode(b, t, nil, {}, up); });
        reject([&](auto *b) { encode(b, (id)buf, buf, {}, up); });
        reject([&](auto *b) { encode(b, t, (id)t, {}, up); });
    }
    reject([&](auto *b) { [b fillBuffer:(id)t range:NSMakeRange(4, 4) value:0]; });
    reject([&](auto *b) { [b copyFromBuffer:(id)t sourceOffset:0 toBuffer:buf destinationOffset:0 size:4]; });

    // The logical extent is 8 + 24 + 16. No padding is needed after the last row.
    auto *cmd = q.commandBuffer;
    auto *b = cmd.blitCommandEncoder;
    [b fillBuffer:buf range:NSMakeRange(8, 16) value:0x19];
    encode(b, t, buf, {}, true);
    [b fillBuffer:buf range:NSMakeRange(0, 48) value:0x71];
    encode(b, t, buf, {}, false);
    [b copyFromBuffer:buf sourceOffset:8 toBuffer:buf destinationOffset:0 size:4];
    [b endEncoding];
    bool caught = false;
    @try { encode(b, t, buf, {}, false); } @catch (NSException *exc) { caught = exc != nil; }
    CHECK(caught && !std::memcmp(buf.contents, guard.data(), guard.size()));
    [cmd commit]; [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence == 1 && e.submissions == 1 && e.waits == 1);
    guard.fill(0x71);
    std::memset(guard.data(), 0x19, 4);
    std::memset(guard.data() + 8, 0x19, 16);
    std::memset(guard.data() + 32, 0x92, 16);
    CHECK(!std::memcmp(buf.contents, guard.data(), guard.size()));

    // One explicit 2D plane. Both directions honor a nonzero origin and
    // stride, including a final row with no trailing padding.
    Region plane;
    plane.image = 40;
    cmd = q.commandBuffer;
    b = cmd.blitCommandEncoder;
    encode(b,t,buf,plane,true);
    [b fillBuffer:buf range:NSMakeRange(0,48) value:0xe1];
    encode(b,t,buf,plane,false);
    [b endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence == 2 && e.submissions == 2 && e.waits == 2);
    guard.fill(0xe1);
    std::memset(guard.data()+8,0x19,16);
    std::memset(guard.data()+32,0x92,16);
    CHECK(!std::memcmp(buf.contents,guard.data(),guard.size()));
    std::puts("PASS shared texture explicit 2D image stride, offset, row guard and short plane rejection");
}

static void packets()
{
    static Events e;
    HostChannel *wire;
    auto *d = device(e, wire);
    auto *q = [d newCommandQueue];
    for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm}) {
        auto *cmd = q.commandBuffer;
        CHECK(probe::textureTransfer(d, cmd, format));
        CHECK(cmd.submittedFence && wire->ib.bytes == 28 * (9 + 3 + 9 + 5));
    }
    CHECK(e.submissions == 2 && e.waits == 2);
    // Packed upload coalesces to four chunks. Padded readback needs two
    // packets per row. Check the addresses as well as the decoded bytes.
    constexpr NSUInteger width = 1025, height = 3, stride = width + 3;
    std::array<uint32_t, width * height> data;
    for (size_t i = 0; i < data.size(); ++i) data[i] = uint32_t(i + 1);
    auto *src = [d newBufferWithBytes:data.data() length:sizeof(data) options:0];
    const auto srcVA = e.lastVA;
    auto *dst = [d newBufferWithLength:stride * height * 4 options:0];
    const auto dstVA = e.lastVA;
    auto *cmd = q.commandBuffer;
    __weak xMetalTexture *weak;
    uint64_t texVA;
    @autoreleasepool {
        auto *t = [d newTextureWithDescriptor:descriptor(width, height)];
        weak = t;
        texVA = e.lastVA;
        auto *b = cmd.blitCommandEncoder;
        Region r{0, 0, {0, 0, 0}, {width, height, 1}, 0, width * 4, 0};
        encode(b, t, src, r, true);
        [b endEncoding];
        b = cmd.blitCommandEncoder;
        r.stride = stride * 4;
        encode(b, t, dst, r, false);
        [b endEncoding];
    }
    CHECK(weak && e.submissions == 2);
    [cmd commit]; [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence == 3 && e.submissions == 3 && e.waits == 3);
    CHECK(wire->ib.bytes == 28 * 10 && !weak);
    auto *ib = static_cast<uint32_t *>(wire->bo(wire->ib.handle).data);
    auto address = [](const uint32_t *p) { return p[0] | uint64_t(p[1]) << 32; };
    for (size_t i = 0; i < 4; ++i, ib += 7) {
        CHECK(ib[1] == (i == 3 ? 3 : 1024));
        CHECK(address(ib + 2) == srcVA + i * 4096 && address(ib + 4) == texVA + i * 4096);
    }
    auto *output = static_cast<uint32_t *>(dst.contents);
    for (size_t j = 0; j < height; ++j) {
        for (size_t i = 0; i < 2; ++i, ib += 7) {
            CHECK(ib[1] == (i ? 1 : 1024));
            CHECK(address(ib + 2) == texVA + j * width * 4 + i * 4096);
            CHECK(address(ib + 4) == dstVA + j * stride * 4 + i * 4096);
        }
        CHECK(!std::memcmp(output + j * stride, data.data() + j * width, width * 4));
        for (size_t i = width; i < stride; ++i) CHECK(!output[j * stride + i]);
    }
}

static void capacityAndWait()
{
    static Events e;
    HostChannel *wire;
    auto *d = device(e, wire);
    auto *q = [d newCommandQueue];
    constexpr NSUInteger rows = sm8850gpu::blit::maxIBWords / sm8850gpu::blit::wordsPerCopy;
    auto *t = [d newTextureWithDescriptor:descriptor(2, rows)];
    auto *buf = [d newBufferWithLength:rows * 4 options:0];
    CHECK(t && buf);
    auto issue = [&](NSUInteger height) {
        auto *cmd = q.commandBuffer;
        auto *b = cmd.blitCommandEncoder;
        [b fillBuffer:buf range:NSMakeRange(0, 4) value:0x64];
        encode(b, t, buf, {0, 0, {0, 0, 0}, {1, height, 1}, 0, 4, 0}, true);
        [b endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        return cmd;
    };
    auto *bad = issue(rows);
    CHECK(bad.error.code == MTLCommandBufferErrorOutOfMemory && !bad.submittedFence);
    CHECK(!e.submissions && !e.waits && e.allocations == 2);
    wire->failMethod = NativeAdrenoMethodWaitFence;
    auto *uncertain = issue(1);
    CHECK(uncertain.status == MTLCommandBufferStatusError && uncertain.submittedFence == 1);
    CHECK(wire->busy && e.submissions == 1 && !e.frees && ![d newTextureWithDescriptor:descriptor()]);
}

static void imageCopies()
{
    static Events a, b;
    HostChannel *wire, *peerWire;
    auto d = device(a,wire), peer = device(b,peerWire);
    auto q = [d newCommandQueue];
    for (auto format : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA32Float}) {
        auto cmd = q.commandBuffer;
        CHECK(probe::textureCopies(d,cmd,format));
        CHECK(cmd.submittedFence && cmd.submittedFence==a.waits);
    }
    auto valid=descriptor();
    auto src=[d newTextureWithDescriptor:valid], dst=[d newTextureWithDescriptor:valid];
    auto shortImage=[d newTextureWithDescriptor:descriptor(8,3)];
    auto foreign=[peer newTextureWithDescriptor:valid];
    valid.pixelFormat=MTLPixelFormatBGRA8Unorm;
    auto wrong=[d newTextureWithDescriptor:valid];
    auto buf=[d newBufferWithLength:256 options:0];
    CHECK(src && dst && shortImage && wrong && foreign && buf);
    std::memset(buf.contents,0x41,256);
    const auto zero=MTLOriginMake(0,0,0);
    const auto size=MTLSizeMake(8,4,1);
    for (unsigned i=0; i<22; ++i) @autoreleasepool {
        auto cmd=q.commandBuffer;
        auto e=cmd.blitCommandEncoder;
        [e fillBuffer:buf range:NSMakeRange(0,256) value:0xa3];
        if (i<4) [e copyFromTexture:src toTexture:i==0 ? src : i==1 ? shortImage : i==2 ? wrong : foreign];
        else if (i<10) [e copyFromTexture:src sourceSlice:i==4 sourceLevel:i==5 toTexture:dst
                         destinationSlice:i==6 destinationLevel:i==7 sliceCount:i==8 ? 2 : 1 levelCount:i==9 ? 0 : 1];
        else if (i<20) [e copyFromTexture:src sourceSlice:0 sourceLevel:0
                             sourceOrigin:MTLOriginMake(i==10 ? NSUIntegerMax : 0,i==11,i==12)
                               sourceSize:MTLSizeMake(i==13 ? NSUIntegerMax : i==14 ? 0 : 8,i==15 ? 5 : 4,i==16 ? 0 : 1)
                                toTexture:dst destinationSlice:0 destinationLevel:0
                        destinationOrigin:MTLOriginMake(i==17,i==18 ? NSUIntegerMax : 0,i==19)];
        else if (i==20) [e copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:32 sourceBytesPerImage:0
                               sourceSize:size toTexture:src destinationSlice:0 destinationLevel:0
                        destinationOrigin:zero options:MTLBlitOptionDepthFromDepthStencil];
        else [e copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size
                       toBuffer:buf destinationOffset:0 destinationBytesPerRow:32 destinationBytesPerImage:0
                        options:MTLBlitOptionStencilFromDepthStencil];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.submittedFence && cmd.status==MTLCommandBufferStatusError &&
              cmd.error.code==MTLCommandBufferErrorInvalidResource);
        CHECK(a.submissions==3 && a.waits==3 && !b.submissions);
        for (unsigned j=0;j<256;++j) CHECK(static_cast<uint8_t *>(buf.contents)[j]==0x41);
    }
    std::puts("PASS 3 texture-to-texture chains, 22 whole-batch rejections");
}

static void resourceSizes()
{
    static Events e;
    HostChannel *wire;
    auto *d=device(e,wire);
    CHECK(!d.currentAllocatedSize);
    @autoreleasepool {
        auto *a=[d newBufferWithLength:4097 options:0];
        CHECK(a.length==4097 && a.allocatedSize==8192 && a.gpuAddress==wire->device.va_start);
        CHECK(wire->bo(e.allocations).va==a.gpuAddress && a.gpuAddress>UINT32_MAX);
        auto *b=[d newBufferWithLength:1 options:0];
        CHECK(b.allocatedSize==4096 && b.gpuAddress==a.gpuAddress+8192);
        CHECK(d.currentAllocatedSize==12288);
        wire->failMap=true;
        CHECK(![d newBufferWithLength:8193 options:0]);
        CHECK(d.currentAllocatedSize==12288);
        CHECK(b.length==1 && a.length==4097);
    }
    CHECK(!d.currentAllocatedSize);
}

static void faultAfterSubmission()
{
    static Events e;
    HostChannel *wire;
    auto *d = device(e, wire);
    auto *q = [d newCommandQueue];
    wire->faultOnWait = true;
    auto *cmd = q.commandBuffer;
    // Correctly copied bytes cannot turn a post-submit fault into success.
    CHECK(!probe::textureTransfer(d, cmd, MTLPixelFormatRGBA8Unorm));
    CHECK(cmd.status == MTLCommandBufferStatusError && cmd.submittedFence == 1 && wire->faults == 1);
    CHECK(e.submissions == 1 && e.waits == 1 && ![d newTextureWithDescriptor:descriptor()]);
}

int main()
{
    @autoreleasepool {
        resources();
        rejection();
        packets();
        capacityAndWait();
        imageCopies();
        resourceSizes();
        faultAfterSubmission();
    }
    std::puts("PASS A840 texture packet layout, bidirectional regions, ownership, guards and failure paths");
}
