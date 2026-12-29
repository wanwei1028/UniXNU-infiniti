// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal.mm"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include <array>
#include <fstream>
#include <string>

using namespace xmetal::driver::test;

@interface xMetalDevice (FormatMatrix)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Capture final : Channel {
    HostChannel host;
    bool raw = true;
    bool checkStorage = false;
    std::array<uint32_t,16> storage{};
    explicit Capture(Events &events) : host(events) {
        host.allowBatch = true;
        host.allowPrivateBuffers = true;
        host.device.va_size = 64u << 20;
        host.params.max_bo_bytes = 8u << 20;
    }
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
        if (method != NativeAdrenoMethodWaitFence || raw) return host.call(method,in,n,out,m);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(host.busy && in && n == sizeof(wait) && !out && !m);
        std::memcpy(&wait,in,n);
        CHECK(wait.fence == host.events.submissions && wait.timeout_ns >= 1000);
        if (wait.timeout_ns == 1000) return kIOReturnTimeout;
        unsigned storageBinds = 0;
        for (unsigned i = 0; i < host.batch.buffer_count; ++i) {
            const auto &ib = host.batch.buffers[i];
            const auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            CHECK((p[0] >> 28) == 4 || (p[0] >> 28) == 7);
            if (checkStorage) {
                bool launch = false;
                const size_t start = (ib.bytes / 4 >= sm8850gpu::context::prefixWords &&
                    !std::memcmp(p, sm8850gpu::context::prefix.data(), sm8850gpu::context::commonWords * 4))
                    ? sm8850gpu::context::prefixWords : 0u;
                for (size_t j = start; j < ib.bytes / 4;) {
                    const uint32_t h = p[j++], type = h >> 28;
                    const unsigned count = h & (type == 4 ? 127u : 16383u);
                    CHECK((type == 4 || type == 7) && count <= ib.bytes / 4 - j);
                    if (type == 4 && ((h >> 8) & 0x3ffffu) == 0xa9f8u) {
                        CHECK(count == 2);
                        const uint64_t base = p[j] | (uint64_t(p[j+1]) << 32);
                        const auto *image = host.translate(base + sizeof(storage),sizeof(storage),1);
                        CHECK(!std::memcmp(image,storage.data(),sizeof(storage)));
                        ++storageBinds;
                    }
                    if (type == 7 && ((h >> 16) & 127u) == 0x33u) {
                        CHECK(count == 4 && p[j] == 0 && p[j+1] == 1 && p[j+2] == 1 && p[j+3] == 1);
                        launch = true;
                    }
                    j += count;
                }
                CHECK(launch);
            }
        }
        CHECK(!checkStorage || storageBinds == 1);
        ++host.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

struct Profile {
    const char *name;
    MTLTextureType type;
    MTLStorageMode mode;
    MTLTextureUsage usage;
    unsigned levels = 1, samples = 1;
    bool optimized = true;
};

constexpr auto shared = MTLStorageModeShared, gpu = MTLStorageModePrivate, mem = MTLStorageModeMemoryless;
constexpr auto r = MTLTextureUsageShaderRead, w = MTLTextureUsageShaderWrite, rt = MTLTextureUsageRenderTarget;
constexpr auto unknown = MTLTextureUsageUnknown, pv = MTLTextureUsagePixelFormatView;
constexpr auto d2 = MTLTextureType2D, ms = MTLTextureType2DMultisample, tb = MTLTextureTypeTextureBuffer;
constexpr Profile profiles[]{
    {"shared.2d.unknown",d2,shared,unknown}, {"shared.2d.read",d2,shared,r},
    {"shared.2d.write",d2,shared,w}, {"shared.2d.readwrite",d2,shared,r|w},
    {"shared.2d.rt",d2,shared,rt}, {"shared.2d.read-rt",d2,shared,r|rt},
    {"shared.2d.readwrite-rt",d2,shared,r|w|rt}, {"shared.2d.view",d2,shared,r|pv},
    {"private.2d.unknown",d2,gpu,unknown}, {"private.2d.read",d2,gpu,r},
    {"private.2d.write",d2,gpu,w}, {"private.2d.readwrite",d2,gpu,r|w},
    {"private.2d.readwrite-view",d2,gpu,r|w|pv},
    {"private.2d.rt",d2,gpu,rt}, {"private.2d.read-rt",d2,gpu,r|rt},
    {"private.2d.readwrite-rt",d2,gpu,r|w|rt}, {"private.2d.view",d2,gpu,r|pv},
    {"memoryless.2d.rt",d2,mem,rt}, {"memoryless.2d.read-rt",d2,mem,r|rt},
    {"shared.2d.mips",d2,shared,r,3}, {"shared.2d.readwrite-mips",d2,shared,r|w,3},
    {"private.2d.mips",d2,gpu,r,3}, {"private.2d.read-rt-mips",d2,gpu,r|rt,3},
    {"memoryless.2d.rt-mips",d2,mem,rt,3},
    {"shared.1d.read",MTLTextureType1D,shared,r},
    {"shared.1d-array.read",MTLTextureType1DArray,shared,r},
    {"shared.2d-array.read",MTLTextureType2DArray,shared,r},
    {"private.2d-array.read",MTLTextureType2DArray,gpu,r},
    {"shared.3d.read",MTLTextureType3D,shared,r},
    {"shared.cube.read",MTLTextureTypeCube,shared,r},
    {"private.cube.read",MTLTextureTypeCube,gpu,r},
    {"shared.cube-array.read",MTLTextureTypeCubeArray,shared,r},
    {"private.cube-array.read",MTLTextureTypeCubeArray,gpu,r},
    {"private.2d-msaa2.rt",ms,gpu,rt,1,2}, {"private.2d-msaa4.rt",ms,gpu,rt,1,4},
    {"private.2d-msaa8.rt",ms,gpu,rt,1,8},
    {"private.2d-msaa-array.rt",MTLTextureType2DMultisampleArray,gpu,rt,1,4},
    {"device.texture-buffer.read",tb,shared,r},
};

MTLTextureDescriptor *descriptor(MTLPixelFormat f, const Profile &p)
{
    auto d = [MTLTextureDescriptor new];
    d.pixelFormat = f;
    d.textureType = p.type;
    d.width = 64;
    d.height = p.type == MTLTextureType1D || p.type == MTLTextureType1DArray || p.type == tb ? 1 : 32;
    if (p.type == MTLTextureTypeCube || p.type == MTLTextureTypeCubeArray ||
        (p.type == d2 && p.mode == gpu && (p.usage & w))) d.height = d.width;
    d.depth = p.type == MTLTextureType3D ? 2 : 1;
    d.arrayLength = p.type == MTLTextureType1DArray || p.type == MTLTextureType2DArray ||
                    p.type == MTLTextureTypeCubeArray || p.type == MTLTextureType2DMultisampleArray ? 2 : 1;
    d.mipmapLevelCount = p.levels;
    d.sampleCount = p.samples;
    d.usage = p.usage;
    d.storageMode = p.mode;
    d.allowGPUOptimizedContents = p.optimized;
    return d;
}

struct Report {
    unsigned number;
    const std::string &name;
    void row(const char *probe, const char *result, std::string why = {}) const {
        std::replace_if(why.begin(),why.end(),[](char c) { return c == '\t' || c == '\n' || c == '\r'; },' ');
        std::printf("%u\t%s\t%s\t%s\t%s\n",number,name.c_str(),probe,result,why.c_str());
    }
    void failure(const char *probe, const char *phase, NSError *error) const {
        row(probe,"rejected",std::string(phase) + (error ? ": " : "") +
            (error ? error.localizedDescription.UTF8String : ""));
    }
};

bool completed(xMetalCommandBuffer *c)
{
    [c commit];
    [c waitUntilCompleted];
    return !c.error && c.status == MTLCommandBufferStatusCompleted && c.submittedFence;
}

void compute(xMetalDevice *d, Capture &capture, xMetalLibrary *lib, MTLPixelFormat f,
             MTLStorageMode mode, MTLTextureUsage usage, NSString *fn, const char *probe,
             const Report &report, bool optimized = true, MTLTextureType kind = d2)
{
    auto t = [d newTextureWithDescriptor:descriptor(f,{probe,kind,mode,usage,1,1,optimized})];
    if (!t) { report.row(probe,"blocked","texture allocation"); return; }
    auto ctx = [d newCommandQueue];
    auto data = [d newBufferWithLength:t.width * 16 options:0];
    NSError *err = nil;
    auto state = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:fn] error:&err];
    if (!state) { report.failure(probe,"compute pipeline",err); return; }
    auto cmd = [ctx commandBuffer];
    auto enc = [cmd computeCommandEncoder];
    CHECK(data && enc);
    [enc setComputePipelineState:state];
    [enc setTexture:t atIndex:0];
    [enc setBuffer:data offset:0 atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [enc endEncoding];
    const bool verifyImage = mode == gpu && (usage & w) && ![fn isEqualToString:@"matrixSample"] &&
                            (f == MTLPixelFormatR16Float || f == MTLPixelFormatRG16Float);
    if (verifyImage) {
        using namespace xmetal::a8xx;
        const ImageSpec spec{colorImageFormat(f), optimized ? Placement::PreferCompressed : Placement::Tiled,
                             uint32_t(t.width), uint32_t(t.height), Color | Storage | (usage & r ? Sampled : 0u)};
        ImageView view{};
        CHECK(bindImage(spec,t.backing->gpuAddress(),t.backing->length(),view) && t.bytesPerRow == view.layout.rowBytes);
        capture.storage = view.storage;
        capture.checkStorage = true;
    }
    capture.raw = false;
    const bool pass = completed(cmd);
    capture.raw = true;
    capture.checkStorage = false;
    if (pass) report.row(probe,"encoded");
    else report.failure(probe,"compute command",cmd.error);
}

void render(xMetalDevice *d, Capture &capture, xMetalLibrary *lib, MTLPixelFormat f,
            MTLStorageMode mode, const char *probe, const Report &report)
{
    auto t = [d newTextureWithDescriptor:descriptor(f,{probe,d2,mode,rt})];
    if (!t) { report.row(probe,"blocked","texture allocation"); return; }
    const bool combined = f == MTLPixelFormatDepth32Float_Stencil8;
    const bool depth = combined || f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm;
    const bool stencil = combined || f == MTLPixelFormatStencil8;
    const bool integer = xmetal::air::unsignedColor(storageFormat(f));
    auto pipeline = [MTLRenderPipelineDescriptor new];
    auto vs = [lib newFunctionWithName:@"matrixVertex"];
    auto fs = [lib newFunctionWithName:integer ? @"matrixUintColor" : @"matrixColor"];
    auto pass = [xMetalRenderPassDescriptor new];
    const auto color = depth || stencil ? MTLPixelFormatBGRA8Unorm : f;
    pipeline.colorAttachments[0].pixelFormat = color;
    pass.colorTexture = depth || stencil ? [d newTextureWithDescriptor:descriptor(color,
        {probe,d2,shared,rt})] : t;
    pass.loadAction = MTLLoadActionClear;
    pass.storeAction = mode == mem && !depth && !stencil ? MTLStoreActionDontCare : MTLStoreActionStore;
    if (depth) {
        pipeline.depthAttachmentPixelFormat = f;
        pass.depthTexture = t;
        pass.depthLoadAction = MTLLoadActionClear;
        pass.depthStoreAction = mode == mem ? MTLStoreActionDontCare : MTLStoreActionStore;
        pass.clearDepth = 0.5;
    }
    if (stencil) {
        pipeline.stencilAttachmentPixelFormat = f;
        pass.stencilTexture = t;
        pass.stencilLoadAction = MTLLoadActionClear;
        pass.stencilStoreAction = mode == mem ? MTLStoreActionDontCare : MTLStoreActionStore;
        pass.clearStencil = 7;
    }
    NSError *err = nil;
    auto state = [d newRenderPipelineStateWithDescriptor:pipeline vertexFunction:vs fragmentFunction:fs error:&err];
    if (!state) { report.failure(probe,"render pipeline",err); return; }
    auto queue = [d newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    CHECK(pass.colorTexture);
    if (!enc) { report.row(probe,"rejected","render encoder"); return; }
    [enc setRenderPipelineState:state];
    __attribute__((objc_precise_lifetime)) xMetalTexture *source = nil;
    if (integer) {
        source = [d newTextureWithDescriptor:descriptor(f,{probe,d2,shared,r})];
        CHECK(source);
        [enc setFragmentTexture:source atIndex:0];
    }
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
    capture.raw = false;
    const bool ok = completed(cmd);
    capture.raw = true;
    if (ok) report.row(probe,"encoded");
    else report.failure(probe,"render command",cmd.error);
}

void typedBuffer(xMetalDevice *d, Capture &capture, xMetalLibrary *lib, MTLPixelFormat f,
                 const Report &report)
{
    constexpr const char *probe = "compute.texture-buffer.pair";
    auto a = [d newBufferWithLength:4096 options:0];
    auto b = [d newBufferWithLength:4096 options:0];
    CHECK(a && b);
    auto from = [a newTextureWithDescriptor:descriptor(f,{probe,tb,shared,r}) offset:0 bytesPerRow:1024];
    if (!from) { report.row(probe,"blocked","source buffer view"); return; }
    const auto out = f == MTLPixelFormatRGBA32Float ? f : MTLPixelFormatRGBA8Unorm;
    auto to = [b newTextureWithDescriptor:descriptor(out,{probe,tb,shared,w}) offset:0 bytesPerRow:1024];
    CHECK(to);
    NSError *err = nil;
    auto state = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"matrixBufferPair"] error:&err];
    if (!state) { report.failure(probe,"buffer-pair pipeline",err); return; }
    auto queue = [d newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:state];
    [enc setTexture:from atIndex:0];
    [enc setTexture:to atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [enc endEncoding];
    capture.raw = false;
    const bool ok = completed(cmd);
    capture.raw = true;
    if (ok) report.row(probe,"encoded");
    else report.failure(probe,"buffer-pair command",cmd.error);
}

void blits(xMetalDevice *d, MTLPixelFormat f, const Report &report)
{
    constexpr const char *probe = "blit.shared.roundtrip";
    auto td = descriptor(f,{probe,d2,shared,r});
    auto src = [d newTextureWithDescriptor:td];
    if (!src) { report.row(probe,"blocked","texture allocation"); return; }
    auto dst = [d newTextureWithDescriptor:td];
    const auto block = xmetal::astcBlock(f);
    const auto row = block ? block.rowBytes(uint32_t(td.width)) : td.width * texelSize(f);
    const auto bytes = row * (block ? block.rows(uint32_t(td.height)) : td.height);
    std::vector<uint8_t> pattern(bytes);
    for (size_t i = 0; i < bytes; ++i) pattern[i] = uint8_t(i * 13u + i / 16u);
    auto input = [d newBufferWithBytes:pattern.data() length:bytes options:0];
    auto output = [d newBufferWithLength:bytes options:0];
    CHECK(dst && input && output);
    auto queue = [d newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto enc = [cmd blitCommandEncoder];
    const auto size = MTLSizeMake(td.width,td.height,1);
    const auto zero = MTLOriginMake(0,0,0);
    [enc copyFromBuffer:input sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:0
             sourceSize:size toTexture:src destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    [enc copyFromTexture:src toTexture:dst];
    [enc copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size
                toBuffer:output destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:0];
    [enc endEncoding];
    if (completed(cmd)) {
        CHECK(!std::memcmp(pattern.data(),output.contents,bytes));
        report.row(probe,"replayed");
    } else report.failure(probe,"blit command",cmd.error);
}

void privateBlits(xMetalDevice *d, Capture &capture, MTLPixelFormat f, const Report &report)
{
    const bool ds = f == MTLPixelFormatDepth32Float_Stencil8;
    auto td = descriptor(f,{"",d2,gpu,rt});
    auto src = [d newTextureWithDescriptor:td];
    auto dst = src ? [d newTextureWithDescriptor:td] : nil;
    auto chain = [d newTextureWithDescriptor:descriptor(f,{"",d2,gpu,r,3})];
    auto q = [d newCommandQueue];
    auto submit = [&](const char *probe, auto encode) {
        auto c = [q commandBuffer];
        auto b = [c blitCommandEncoder];
        encode(b);
        [b endEncoding];
        capture.raw = false;
        const bool ok = completed(c);
        capture.raw = true;
        if (ok) report.row(probe,"encoded");
        else report.failure(probe,"private blit command",c.error);
    };
    constexpr const char *copy = "blit.private.same-format";
    if (!src) report.row(copy,"blocked","texture allocation");
    else {
        CHECK(dst);
        submit(copy,[&](auto b) { [b copyFromTexture:src toTexture:dst]; });
    }
    auto io = [&](const char *probe, xMetalTexture *tex, NSUInteger level, MTLBlitOption opts) {
        if (!tex) { report.row(probe,"blocked","texture allocation"); return; }
        const auto dims = MTLSizeMake(tex.width >> level,tex.height >> level,1);
        const auto cpp = opts == MTLBlitOptionStencilFromDepthStencil ? 1 :
                        opts == MTLBlitOptionDepthFromDepthStencil ? 4 : texelSize(f);
        const auto row = dims.width * cpp;
        const auto zero = MTLOriginMake(0,0,0);
        auto input = [d newBufferWithLength:row*dims.height options:0];
        auto output = [d newBufferWithLength:row*dims.height options:0];
        CHECK(input && output);
        submit(probe,[&](auto b) {
            [b copyFromBuffer:input sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:0
                       sourceSize:dims toTexture:tex destinationSlice:0 destinationLevel:level
                destinationOrigin:zero options:opts];
            [b copyFromTexture:tex sourceSlice:0 sourceLevel:level sourceOrigin:zero sourceSize:dims
                       toBuffer:output destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:0
                        options:opts];
        });
    };
    io("blit.private.single-level-buffer",src,0,MTLBlitOptionNone);
    io("blit.private.mip1-buffer",chain,1,MTLBlitOptionNone);
    if (ds) {
        io("blit.private.depth-plane",src,0,MTLBlitOptionDepthFromDepthStencil);
        io("blit.private.stencil-plane",src,0,MTLBlitOptionStencilFromDepthStencil);
    }
}

void mipmap(xMetalDevice *d, Capture &capture, MTLPixelFormat f, MTLStorageMode mode,
            const char *probe, const Report &report)
{
    auto t = [d newTextureWithDescriptor:descriptor(f,{probe,d2,mode,r,3})];
    if (!t) { report.row(probe,"blocked","texture allocation"); return; }
    auto queue = [d newCommandQueue];
    auto cmd = [queue commandBuffer];
    auto enc = [cmd blitCommandEncoder];
    [enc generateMipmapsForTexture:t];
    [enc endEncoding];
    capture.raw = false;
    const bool ok = completed(cmd);
    capture.raw = true;
    if (ok) report.row(probe,"encoded");
    else report.failure(probe,"mipmap command",cmd.error);
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 3) return 2;
    std::ifstream inventory(argv[1]);
    CHECK(inventory);
    Events events;
    @autoreleasepool {
        auto channel = std::make_unique<Capture>(events);
        auto &capture = *channel;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d = [[xMetalDevice alloc] initWithSession:session];
        NSError *err = nil;
        auto lib = [d newLibraryWithFile:[NSString stringWithUTF8String:argv[2]] error:&err];
        CHECK(d && lib && !err);
        std::puts("id\tformat\tprobe\tresult\treason");
        unsigned number = 0, available = 0, count = 0;
        std::string name;
        while (inventory >> number >> name >> available) @autoreleasepool {
            ++count;
            const Report report{number,name};
            const auto f = MTLPixelFormat(number);
            if (!available) {
                report.row("sdk","not-run","host framework descriptor unavailable");
                report.row("buffer.texture-buffer.format",bufferAlignment(f) ? "mapped" : "rejected",
                           bufferAlignment(f) ? "" : "typed-format allowlist");
                report.row("air.format",storageFormat(f) != xmetal::air::TextureFormat::Invalid ? "mapped" : "rejected",
                           storageFormat(f) == xmetal::air::TextureFormat::Invalid ? "no AIR format mapping" : "");
                continue;
            }
            for (const auto &p : profiles) @autoreleasepool {
                auto td = descriptor(f,p);
                NSUInteger bytes = 0, pitch = 0;
                const auto reason = measureImage(d,td,&bytes,&pitch);
                auto t = [d newTextureWithDescriptor:td];
                CHECK(!reason || !t);
                if (t) CHECK(t.pixelFormat == f && t.textureType == p.type && t.storageMode == p.mode &&
                             t.width == td.width && t.height == td.height && t.usage == td.usage &&
                             t.depth == td.depth && t.arrayLength == td.arrayLength &&
                             t.sampleCount == td.sampleCount && t.mipmapLevelCount == td.mipmapLevelCount);
                report.row(p.name,t ? "created" : "rejected", t ? "" : reason ?: "backing allocation");
            }
            for (auto usage : {r,w}) @autoreleasepool {
                const auto probe = usage == r ? "buffer.texture-buffer.read" : "buffer.texture-buffer.write";
                auto b = [d newBufferWithLength:4096 options:0];
                CHECK(b);
                auto t = [b newTextureWithDescriptor:descriptor(f,{probe,tb,shared,usage}) offset:0 bytesPerRow:1024];
                report.row(probe,t ? "created" : "rejected",t ? "" : "buffer view descriptor");
            }
            const bool integer = xmetal::air::unsignedColor(storageFormat(f)) || f == MTLPixelFormatR16Uint;
            NSString *sampler = integer ? @"matrixReadUint" : @"matrixSample";
            NSString *writer = integer ? @"matrixWriteU16" : @"matrixWrite";
            compute(d,capture,lib,f,shared,r,sampler,"compute.shared.read",report);
            compute(d,capture,lib,f,gpu,r,sampler,"compute.private.read",report);
            compute(d,capture,lib,f,shared,w,writer,"compute.shared.write",report);
            compute(d,capture,lib,f,gpu,w,writer,"compute.private.write",report);
            compute(d,capture,lib,f,gpu,r|w,@"matrixReadWrite","compute.private.readwrite",report);
            if (!integer) {
                compute(d,capture,lib,f,shared,r,@"matrixSampleArray","compute.shared.2d-array.sample",
                        report,true,MTLTextureType2DArray);
                compute(d,capture,lib,f,shared,r,@"matrixSampleVolume","compute.shared.3d.sample",
                        report,true,MTLTextureType3D);
            }
            if (f == MTLPixelFormatR16Float || f == MTLPixelFormatRG16Float) {
                compute(d,capture,lib,f,gpu,w,writer,"compute.private.write-uncompressed",report,false);
                compute(d,capture,lib,f,gpu,r|w,sampler,"compute.private.read-writable",report);
            }
            typedBuffer(d,capture,lib,f,report);
            render(d,capture,lib,f,shared,"draw.shared",report);
            render(d,capture,lib,f,gpu,"draw.private",report);
            render(d,capture,lib,f,mem,"draw.memoryless",report);
            blits(d,f,report);
            privateBlits(d,capture,f,report);
            mipmap(d,capture,f,shared,"mipmap.shared",report);
            mipmap(d,capture,f,gpu,"mipmap.private",report);
        }
        CHECK(count && inventory.eof() && events.submissions == events.waits);
    }
    CHECK(events.waitForClose());
}
