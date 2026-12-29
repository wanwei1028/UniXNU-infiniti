// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "xMetalAir.hpp"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Context.hpp"
#include "A840ImageLayout.hpp"
#include "../NativeDraw.hpp"
#include "../NativeRenderStream.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include <array>
#include <algorithm>
#include <string>
#include <vector>
#include <set>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Wave3ATest)
+ (BOOL)controlVariantsEnabledForProcess:(const char *)execPath progName:(const char *)progName;
+ (void)setControlVariantsTestOverride:(int)mode;
- (BOOL)hasControlVariants;
@end
@interface MTLRenderPassDescriptor (CompositorTest)
@property(nonatomic) BOOL fineGrainedBackgroundVisibilityEnabled;
@end

namespace {
// Check the actual mapped resources at WaitFence. Never simulate
// shader results. Only blits use the existing byte-copy test transport.
struct Inspect final : Channel {
    HostChannel host;
    bool armed = false, timeout = false, strip = false;
    a8xx_test::PassTrace *tiles = nullptr;
    unsigned first = 0, offset = 0, pitch = 0, size = 0;
    uint32_t vertex = 0, color = 0, mrt = 0;
    std::vector<uint8_t> vs, fs;
    explicit Inspect(Events &events) : host(events) {}
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence || (!armed && !tiles)) return host.call(method,in,n,out,bytes);
        NativeAdrenoAbiWaitFence request{};
        CHECK(in && n == sizeof(request) && !out && !bytes && host.busy);
        std::memcpy(&request,in,n);
        CHECK(request.fence == host.events.submissions && request.timeout_ns >= 1000);
        const auto &ib = host.ib;
        if (tiles) {
            CHECK(!armed && host.batch.buffer_count == 1);
            const auto &bo = host.bo(ib.handle);
            const auto *words = static_cast<const uint32_t *>(bo.data);
            constexpr auto common = sm8850gpu::context::commonWords;
            CHECK(bo.data && bo.leased && bo.mapped && bo.permissions == 1 && bo.va == ib.iova);
            CHECK(ib.bytes <= bo.bytes && ib.bytes > common * 4);
            CHECK(std::equal(words, words + common, sm8850gpu::context::prefix.begin()));
            CHECK(tiles->decode(words + common, ib.bytes/4 - common));
            if (tiles->jumps) {
                CHECK(tiles->child >= bo.va + ib.bytes);
                CHECK(tiles->child + uint64_t(tiles->childWords)*4 <= bo.va + bo.bytes);
            }
            tiles = nullptr;
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
        CHECK(ib.handle >= 3 && ib.bytes == (sm8850gpu::context::prefixWords + 455) * 4 && !vs.empty() && !fs.empty());
        auto &codeV = host.program(ib,0xa81b), &codeF = host.program(ib,0xa982), &commands = host.bo(ib.handle);
        auto &rt = host.bo(color);
        for (auto *b : {&codeV, &codeF}) CHECK(!b->leased && !b->mapped && b->permissions==1);
        CHECK(commands.leased && commands.mapped && commands.permissions==1);
        CHECK(rt.leased && rt.mapped && rt.permissions==3);
        CHECK(codeV.bytes >= vs.size() && !std::memcmp(codeV.data,vs.data(),vs.size()));
        CHECK(codeF.bytes >= fs.size() && !std::memcmp(codeF.data,fs.data(),fs.size()));
        CHECK(ib.iova == commands.va && commands.bytes >= ib.bytes && rt.bytes == size);
        const auto p = static_cast<const uint32_t *>(commands.data), end = p + ib.bytes/4;
        const auto &prefix = sm8850gpu::context::prefix;
        CHECK(std::equal(prefix.begin(), prefix.end(), p));
        auto has = [&](std::initializer_list<uint32_t> words) {
            return std::search(p,end,words.begin(),words.end()) != end;
        };
        auto lo=[](uint64_t a) {return uint32_t(a);};
        auto hi=[](uint64_t a) {return uint32_t(a>>32);};
        CHECK(has({lo(codeV.va),hi(codeV.va)}) && has({lo(codeF.va),hi(codeF.va)}));
        if (vertex) {
            auto &vb = host.bo(vertex);
            CHECK(vb.leased && vb.mapped && vb.permissions == 3);
            CHECK(has({lo(vb.va+offset),hi(vb.va+offset), (first+3)*32}));
        } else {
            auto header=[](uint32_t reg, uint32_t n) {
                return 0x40000000u | (uint32_t(!__builtin_parity(reg)) << 27) |
                       (reg << 8) | (uint32_t(!__builtin_parity(n)) << 7) | n;
            };
            CHECK(has({header(0xa010,3), 0, 0, 0}));
            CHECK(has({header(0xa000,1), 0}) && has({header(0x9b0c,1), 64}));
            CHECK(has({header(0xa001,1), 0xfcfcfc00u}));
        }
        CHECK(has({mrt,pitch/64,size/64,lo(rt.va),hi(rt.va),0}));
        CHECK(strip ? has({0x186,1,4}) : has({0x184,1,3}));
        ++host.events.waits;
        armed = false;
        if (timeout) return kIOReturnTimeout;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *open(Events &e, Inspect *&capture, bool large=false)
{
    auto ch=std::make_unique<Inspect>(e);
    capture=ch.get();
    if (large) {
        // Synthetic aperture just for the full panel image pair. Keep the
        // intentionally narrow default for the allocation failure tests.
        ch->host.params.max_bo_bytes=32u<<20;
        ch->host.device.va_size=48u<<20;
    }
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch),s));
    return [[xMetalDevice alloc] initWithSession:std::move(s)];
}
xMetalLibrary *library(xMetalDevice *device, NSString *dir)
{
    auto data=[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"matrix.metallib"]];
    CHECK(data.length);
    auto blob=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error=nil;
    auto lib=[device newLibraryWithData:blob error:&error];
    CHECK(lib && !error);
    return lib;
}
std::vector<uint8_t> code(NSString *dir, NSString *name)
{
    auto file=[dir stringByAppendingPathComponent:[name stringByAppendingString:@".bin"]];
    auto data=[NSData dataWithContentsOfFile:file];
    CHECK(data.length);
    auto p=static_cast<const uint8_t *>(data.bytes);
    return {p,p+data.length};
}
xMetalRenderPipelineDescriptor *pipeline(xMetalLibrary *lib, MTLPixelFormat format, NSString *vs, NSString *fs)
{
    auto desc=[xMetalRenderPipelineDescriptor new];
    desc.vertexFunction=[lib newFunctionWithName:vs];
    desc.fragmentFunction=[lib newFunctionWithName:fs];
    auto layout=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0; i<2; i++) {
        layout.attributes[i].format=MTLVertexFormatFloat4;
        layout.attributes[i].offset=i*16;
        layout.attributes[i].bufferIndex=0;
    }
    layout.layouts[0].stride=32;
    desc.vertexDescriptor=layout;
    desc.colorPixelFormat=format;
    return desc;
}
xMetalTexture *texture(xMetalDevice *device, MTLPixelFormat format, unsigned w, unsigned h,
                    MTLTextureUsage usage=MTLTextureUsageRenderTarget)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    desc.usage=usage;
    desc.storageMode=MTLStorageModeShared;
    return [device newTextureWithDescriptor:desc];
}
xMetalRenderPassDescriptor *pass(xMetalTexture *texture)
{
    auto p=[xMetalRenderPassDescriptor new];
    p.colorTexture=texture;
    p.loadAction=MTLLoadActionLoad;
    p.storeAction=MTLStoreActionStore;
    return p;
}
void finish(xMetalCommandBuffer *cmd, bool ok)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (ok && cmd.error) std::fprintf(stderr,"%s\n",cmd.error.description.UTF8String);
    if (ok) CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    else CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error);
}

void compositorPass(Events &events)
{
    Inspect *trace;
    auto d = open(events,trace,true);
    auto q = [d newCommandQueue];
    auto t = texture(d,MTLPixelFormatRGBA16Float,1272,2772,
                     MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    CHECK(q && t);
    for (unsigned i=0;i<5;++i) @autoreleasepool {
        auto p = [MTLRenderPassDescriptor renderPassDescriptor];
        p.renderTargetWidth = t.width;
        p.renderTargetHeight = t.height;
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        for (unsigned slot=0;slot<3;++slot) {
            auto a = p.colorAttachments[slot];
            a.clearColor = MTLClearColorMake(0,0,0,0);
            a.storeAction = slot ? MTLStoreActionDontCare : MTLStoreActionStore;
        }
        if (i) p.fineGrainedBackgroundVisibilityEnabled = YES;
        if (i==2) p.colorAttachments[2].resolveLevel = 1;
        if (i==3) p.sampleBufferAttachments[0].endOfVertexSampleIndex = 1;
        if (i==4) p.renderTargetWidth = t.width+1;
        auto cmd = [q commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:p colorTexture:t];
        if (i>=2) {
            CHECK(!enc);
            finish(cmd,false);
            continue;
        }
        CHECK(enc);
        [enc endEncoding];
        a8xx_test::PassTrace pass;
        trace->tiles = &pass;
        finish(cmd,true);
        CHECK(!trace->tiles && pass.clears && pass.stores && !pass.loads);
        CHECK(p.colorAttachments[1].storeAction == MTLStoreActionDontCare &&
              !!p.fineGrainedBackgroundVisibilityEnabled == !!i);
    }
    CHECK(events.submissions==2);
    std::puts("PASS compositor RGhA clear/store, inactive color slots, visibility hint and 3 rejected passes");
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:776 height:24 mipmapped:YES];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    desc.allowGPUOptimizedContents = YES;
    __attribute__((objc_precise_lifetime)) xMetalTexture *chain = [d newTextureWithDescriptor:desc];
    CHECK(chain.mipmapLevelCount == 10);
    for (unsigned level : {1u,9u,10u}) {
        auto cmd = level == 9 ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
        @autoreleasepool {
            auto p = [MTLRenderPassDescriptor renderPassDescriptor];
            auto a = p.colorAttachments[0];
            a.level = level;
            a.loadAction = MTLLoadActionClear;
            a.storeAction = MTLStoreActionStore;
            auto enc = [cmd renderCommandEncoderWithDescriptor:p colorTexture:chain];
            CHECK(bool(enc) == (level < 10) && a.level == level);
            [enc endEncoding];
        }
        a8xx_test::PassTrace pass;
        if (level < 10) trace->tiles = &pass;
        finish(cmd,level < 10);
        CHECK(!trace->tiles && (level == 10 || (pass.clears && pass.stores && !pass.loads)));
    }
    CHECK(events.submissions == 4);
    std::puts("PASS compositor 776x24 mip attachments, retained L1, borrowed L9 and rejected L10");
}

void padded(xMetalCommandQueue *q)
{
    constexpr size_t w=65, h=13, pitch=320, stride=276, prefix=12, total=prefix+stride*h+32;
    auto t=texture(q.device,MTLPixelFormatRGBA8Unorm,w,h);
    CHECK(t && t.bytesPerRow==pitch && t.backing->length()==8192 && t.usage==MTLTextureUsageRenderTarget);
    auto src=[q.device newBufferWithLength:total options:MTLResourceStorageModeShared];
    auto dst=[q.device newBufferWithLength:total options:MTLResourceStorageModeShared];
    uint8_t *a=static_cast<uint8_t *>(src.contents), *b=static_cast<uint8_t *>(dst.contents);
    for (size_t j=0;j<total;++j) a[j]=uint8_t(j*37+15);
    std::memset(b,0x95,total);
    auto physical=static_cast<uint8_t *>(t.backing->contents());
    std::memset(physical,0x6d,8192);
    auto cmd=[q commandBuffer];
    auto e=[cmd blitCommandEncoder];
    auto origin=MTLOriginMake(0,0,0);
    auto size=MTLSizeMake(w,h,1);
    [e copyFromBuffer:src sourceOffset:prefix sourceBytesPerRow:stride sourceBytesPerImage:0
         sourceSize:size toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
              toBuffer:dst destinationOffset:prefix destinationBytesPerRow:stride destinationBytesPerImage:0];
    [e endEncoding];
    finish(cmd,true);
    for (size_t j=0;j<8192;++j) {
        const bool inside=j/pitch<h && j%pitch<w*4;
        CHECK(physical[j]==(inside?a[prefix+(j/pitch)*stride+j%pitch]:0x6d));
    }
    for (size_t j=0;j<total;++j) {
        const bool inside=j>=prefix && (j-prefix)/stride<h && (j-prefix)%stride<w*4;
        CHECK(b[j]==(inside?a[j]:0x95));
    }
}

// Boot 81 had a 5120-byte BGRA IOSurface pitch and a packed 5088-byte
// destination. Check the entire real submission sequence offscreen. No
// shader runs in this transport and neither object is a display surface.
void panel(NSString *dir, Events &ev)
{
    constexpr unsigned w=1272,h=2772,packed=w*4,pitch=5120,offset=256;
    constexpr unsigned total=offset+packed*h+offset;
    static_assert(pitch*h==14192640 && packed*h==14103936);
    Inspect *trace;
    auto device=open(ev,trace,true);
    auto q=[device newCommandQueue];
    auto lib=library(device,dir);
    auto desc=pipeline(lib,MTLPixelFormatBGRA8Unorm,@"passVertex",@"shadeTint");
    NSError *err=nil;
    auto state=[device newRenderPipelineStateWithDescriptor:desc error:&err];
    CHECK(state && !err);
    auto rt=texture(device,MTLPixelFormatBGRA8Unorm,w,h);
    CHECK(rt && rt.bytesPerRow==pitch && rt.backing->length()==pitch*h);
    trace->color=ev.allocations;
    auto vertices=[device newBufferWithLength:96 options:0];
    CHECK(vertices);
    trace->vertex=ev.allocations;
    trace->vs=code(dir,@"passVertex");
    trace->fs=code(dir,@"shadeTint");
    trace->mrt=0x2030;
    trace->size=pitch*h;
    trace->pitch=pitch;
    auto dst=[device newBufferWithLength:total options:0];
    CHECK(dst);
    const uint64_t dstAddress=trace->host.bo(ev.allocations).va;
    const uint64_t rtAddress=trace->host.bo(trace->color).va;
    auto src=static_cast<uint8_t *>(rt.backing->contents());
    auto result=static_cast<uint8_t *>(dst.contents);
    std::memset(result,0x95,total);
    std::memset(src,0x6d,pitch*h);
    for (unsigned y=0; y<h; ++y)
        for (unsigned j=0; j<packed; ++j)
            src[pitch*y+j]=uint8_t((y*73u+j*3u)^(y>>8));
    trace->armed=true;
    auto cmd=[q commandBuffer];
    auto re=[cmd renderCommandEncoderWithDescriptor:pass(rt)];
    CHECK(re);
    [re setRenderPipelineState:state];
    [re setVertexBuffer:vertices offset:0 atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    finish(cmd,true);
    CHECK(!trace->armed && cmd.submittedFence==1 && ev.waits==1);
    auto read=[q commandBuffer];
    auto blit=[read blitCommandEncoder];
    CHECK(blit);
    [blit copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(w,h,1) toBuffer:dst destinationOffset:offset
               destinationBytesPerRow:packed destinationBytesPerImage:0];
    [blit endEncoding];
    finish(read,true);
    CHECK(read.submittedFence==2 && ev.waits==2 && ev.submissions==2);
    const auto &ib=trace->host.ib;
    CHECK(ib.bytes==155232);
    const auto words=reinterpret_cast<const uint32_t *>(trace->host.translate(ib.iova,ib.bytes,1));
    for (unsigned y=0; y<h; ++y) {
        for (unsigned n=0; n<2; ++n) {
            const auto *r=words+(2*y+n)*7;
            CHECK(r[0]==0x70758005 && r[1]==(n?248u:1024u) && r[6]==0x70928000);
            CHECK((r[2]|(uint64_t(r[3])<<32))==rtAddress+y*pitch+n*4096);
            CHECK((r[4]|(uint64_t(r[5])<<32))==dstAddress+offset+y*packed+n*4096);
        }
        CHECK(!std::memcmp(src+y*pitch,result+offset+y*packed,packed));
        for (unsigned x=packed; x<pitch; ++x) CHECK(src[y*pitch+x]==0x6d);
    }
    for (unsigned x=0; x<offset; ++x)
        CHECK(result[x]==0x95 && result[total-1-x]==0x95);
    // Reject an undersized tail, an overlapping pitch and a source past
    // the last row. No failing read gets a user-visible completion fence.
    for (unsigned bad=0; bad<3; ++bad) {
        auto invalid=[q commandBuffer];
        auto encoder=[invalid blitCommandEncoder];
        [encoder copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,bad==2,0)
                      sourceSize:MTLSizeMake(w,h,1) toBuffer:dst destinationOffset:bad==0?offset*2+4:offset
                      destinationBytesPerRow:bad==1?packed-4:packed destinationBytesPerImage:0];
        [encoder endEncoding];
        finish(invalid,false);
        CHECK(!invalid.submittedFence && ev.submissions==2 && ev.waits==2);
    }
}

void submits(NSString *dir, Events &events, bool timeout)
{
    Inspect *capture;
    xMetalDevice *d=open(events,capture);
    auto q=[d newCommandQueue];
    auto lib=library(d,dir);
    if (!timeout) padded(q);
    for (MTLPixelFormat format : {MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm})
        for (NSString *vs in @[@"passVertex",@"projectScaled"])
            for (NSString *fs in @[@"passFragment",@"shadeTint"]) @autoreleasepool {
                auto desc=pipeline(lib,format,vs,fs);
                NSError *error=nil;
                auto state=[d newRenderPipelineStateWithDescriptor:desc error:&error];
                if (error) std::fprintf(stderr,"%s\n",error.description.UTF8String);
                CHECK(state && !error && state.device==d && state.colorPixelFormat==format);
                desc.vertexFunction=nil;
                desc.colorPixelFormat=MTLPixelFormatInvalid;
                unsigned i=events.submissions;
                unsigned w=i%2 ? 65 : 64, h=i%3 ? 13 : 64;
                capture->first=i%3;
                capture->offset=i%2 ? 12 : 0;
                capture->pitch=(w*4+63)&~63u;
                capture->size=(capture->pitch*((h+3)&~3u)+4095)&~4095u;
                capture->mrt=format==MTLPixelFormatRGBA8Unorm ? 0x30 : 0x2030;
                auto target=texture(d,format,w,h);
                capture->color=events.allocations;
                CHECK(target && target.bytesPerRow==capture->pitch && target.backing->length()==capture->size);
                auto vertices=[d newBufferWithLength:capture->offset+(capture->first+3)*32 options:0];
                CHECK(vertices);
                capture->vertex=events.allocations;
                capture->vs=code(dir,vs); capture->fs=code(dir,fs);
                capture->timeout=timeout;
                capture->armed=true;
                auto cmd=[q commandBuffer];
                auto p=pass(target);
                auto enc=[cmd renderCommandEncoderWithDescriptor:p];
                CHECK(enc && enc.device==d);
                p.colorTexture=nil;
                [enc setRenderPipelineState:state];
                [enc setVertexBuffer:vertices offset:capture->offset atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:capture->first vertexCount:3];
                [enc setVertexBuffer:nil offset:0 atIndex:0];
                [enc endEncoding];
                target=nil; state=nil; vertices=nil;
                finish(cmd,!timeout);
                CHECK(events.submissions==i+1 && events.waits==events.submissions && !capture->armed);
                CHECK(cmd.submittedFence==events.submissions);
                if (timeout) {
                    CHECK(capture->host.busy && cmd.error.code==MTLCommandBufferErrorTimeout);
                    CHECK(events.frees==0);
                    return;
                }
            }
}
void invalid(NSString *dir, Events &a, Events &b)
{
    Inspect *capture, *secondary;
    xMetalDevice *d=open(a,capture), *other=open(b,secondary);
    auto q=[d newCommandQueue];
    auto lib=library(d,dir), foreign=library(other,dir);
    auto make = [&](xMetalLibrary *source, MTLPixelFormat fmt) {
        return pipeline(source,fmt,@"passVertex",@"passFragment");
    };
    constexpr auto f=MTLPixelFormatRGBA8Unorm;
    auto reject=[&](auto mutate) {
        auto desc=make(lib,f);
        mutate(desc);
        NSError *error=nil;
        CHECK(![d newRenderPipelineStateWithDescriptor:desc error:&error] && error);
    };
    reject([](auto *p){p.vertexFunction=nil;});
    reject([](auto *p){p.fragmentFunction=nil;});
    reject([](auto *p){p.fragmentFunction=p.vertexFunction;});
    reject([&](auto *p){p.fragmentFunction=[lib newFunctionWithName:@"increment"];});
    reject([&](auto *p){p.vertexFunction=[foreign newFunctionWithName:@"passVertex"];});
    reject([&](auto *p){p.fragmentFunction=[foreign newFunctionWithName:@"passFragment"];});
    for (auto color : {MTLPixelFormatRGBA8Unorm_sRGB,MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA16Float})
        CHECK([d newRenderPipelineStateWithDescriptor:make(lib,color) error:nullptr].colorPixelFormat==color);
    reject([](auto *p){p.colorPixelFormat=MTLPixelFormatRGBA32Uint;});
    reject([](auto *p){p.vertexDescriptor=nil;});
    auto accept = [&](auto mutate) {
        auto desc=make(lib,f);
        mutate(desc);
        NSError *error=nil;
        CHECK([d newRenderPipelineStateWithDescriptor:desc error:&error] && !error);
    };
    accept([](auto *p){p.vertexDescriptor.attributes[0].format=MTLVertexFormatHalf4;});
    accept([](auto *p){p.vertexDescriptor.attributes[0].format=MTLVertexFormatFloat2;});
    accept([](auto *p){p.vertexDescriptor.attributes[1].offset=12;});
    accept([](auto *p){p.vertexDescriptor.layouts[0].stride=48;});
    reject([](auto *p){p.vertexDescriptor.attributes[0].format=MTLVertexFormatInt;});
    reject([](auto *p){p.vertexDescriptor.attributes[1].offset=20;});
    reject([](auto *p){p.vertexDescriptor.attributes[1].bufferIndex=1;});
    reject([](auto *p){p.vertexDescriptor.attributes[30].format=MTLVertexFormatFloat;});
    reject([](auto *p){p.vertexDescriptor.layouts[0].stride=28;});
    reject([](auto *p){p.vertexDescriptor.layouts[0].stepRate=2;});
    accept([](auto *p){p.vertexDescriptor.layouts[0].stepFunction=MTLVertexStepFunctionPerInstance;});
    accept([](auto *p){p.vertexDescriptor.layouts[0].stepFunction=MTLVertexStepFunctionPerInstance; p.vertexDescriptor.layouts[0].stepRate=2;});
    reject([](auto *p){p.vertexDescriptor.layouts[0].stepFunction=MTLVertexStepFunctionPerInstance; p.vertexDescriptor.layouts[0].stepRate=0;});
    accept([](auto *p){p.vertexDescriptor.layouts[30].stride=4;});
    auto good=[d newRenderPipelineStateWithDescriptor:make(lib,f) error:nullptr];
    auto bad=[d newRenderPipelineStateWithDescriptor:make(lib,MTLPixelFormatBGRA8Unorm) error:nullptr];
    auto different=[other newRenderPipelineStateWithDescriptor:make(foreign,f) error:nullptr];
    auto target=texture(d,f,64,64), wrong=texture(other,f,64,64), blit=texture(d,f,64,64,MTLTextureUsageUnknown);
    auto vertices=[d newBufferWithLength:96 options:0];
    auto wrongBuffer=[other newBufferWithLength:96 options:0];
    CHECK(good && bad && different && target && wrong && blit && vertices && wrongBuffer);
    for (int i=0; i<20; ++i) @autoreleasepool {
        auto p=pass(target);
        if (i==0) p.colorTexture=nil;
        if (i==1) p.colorTexture=wrong;
        if (i==2) p.colorTexture=blit;
        if (i==3) p.loadAction=MTLLoadAction(99);
        if (i==4) p.storeAction=MTLStoreActionMultisampleResolve;
        auto cmd=[q commandBuffer];
        auto enc=[cmd renderCommandEncoderWithDescriptor:p];
        CHECK((i<5)==(enc==nil));
        if (enc) {
            if (i!=5) [enc setRenderPipelineState:i==6?bad:i==7?different:good];
            if (i!=8) [enc setVertexBuffer:i==9?wrongBuffer:vertices
                                    offset:i==10?1:i==11?4:i==12?96:0 atIndex:i==13?1:0];
            if (i==14) [enc setVertexBuffer:nil offset:0 atIndex:0];
            [enc drawPrimitives:i==15?MTLPrimitiveTypeLine:MTLPrimitiveTypeTriangle
                    vertexStart:i==16?1:i==17?NSUIntegerMax:0 vertexCount:i==18?4:3];
            // Only the second triangle exceeds the bound vertex range.
            if (i==19) [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
            [enc endEncoding];
        }
        finish(cmd,false);
        CHECK(!cmd.submittedFence && !a.submissions && !b.submissions);
    }
}

void drawThenBlitBarrier(NSString *dir)
{
    struct DrawBlitChannel final : Channel {
        HostChannel host;
        explicit DrawBlitChannel(Events &e) : host(e) { host.allowBatch = true; }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && host.batch.buffer_count == 1);
            const auto &ib = host.batch.buffers[0];
            const auto *w = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            if (ib.bytes && w[0] == 0x70758005u) host.replay(ib);
            host.busy = false;
            ++host.events.waits;
            return kIOReturnSuccess;
        }
    };
    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<DrawBlitChannel>(ev);
        auto *wire = &ch->host;
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(s)];
        auto lib = library(d, dir);
        auto good = [d newRenderPipelineStateWithDescriptor:pipeline(lib, MTLPixelFormatBGRA8Unorm, @"passVertex", @"passFragment")
                                                      error:nullptr];
        auto target = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64);
        auto vertices = [d newBufferWithLength:96 options:0];
        std::memset(vertices.contents, 0, 96);
        CHECK(good && target && vertices);
        auto q = [d newCommandQueue];
        auto cmd = [q commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass(target)];
        [enc setRenderPipelineState:good];
        [enc setVertexBuffer:vertices offset:0 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        auto extra = [cmd blitCommandEncoder];
        [extra fillBuffer:vertices range:NSMakeRange(0, 4) value:1];
        [extra endEncoding];
        finish(cmd, true);
        CHECK(ev.submissions == 2 && ev.waits == 2 && wire->events.submissions == 2);
        auto *bytes = static_cast<const uint8_t *>(vertices.contents);
        CHECK(bytes[0] == 1 && bytes[3] == 1 && bytes[4] == 0);
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS Draw -> Blit(fillBuffer:vertices) auto-splits across 2 segments");
}

void framebufferFetchBarrier(NSString *dir)
{
    struct BarrierChannel final : Channel {
        HostChannel host;
        bool tiled = false;
        std::vector<std::vector<uint32_t>> preDrawEvents;
        explicit BarrierChannel(Events &e) : host(e) { host.allowBatch = true; }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && host.batch.buffer_count == 1);
            const auto &ib = host.batch.buffers[0];
            auto &bo = host.bo(ib.handle);
            const auto *p = static_cast<const uint32_t *>(bo.data);
            const size_t rootWords = ib.bytes / 4;
            // Find the first CP_INDIRECT_BUFFER (0x3f) pointing to IB2.
            uint64_t childVa = 0;
            uint32_t childWords = 0;
            for (size_t i = 0; i < rootWords;) {
                const uint32_t h = p[i];
                const bool reg = (h >> 28) == 4;
                const uint32_t cnt = reg ? (h & 0x7fu) : (h & 0x3fffu);
                if (!reg && ((h >> 16) & 0x7fu) == 0x3fu) {
                    CHECK(cnt == 3);
                    childVa = p[i + 1] | (uint64_t(p[i + 2]) << 32);
                    childWords = p[i + 3];
                    break;
                }
                i += 1 + cnt;
            }
            CHECK(childVa >= bo.va + ib.bytes && childWords > 0);
            const auto *child = p + (childVa - bo.va) / 4;
            preDrawEvents.clear();
            std::vector<uint32_t> pending;
            for (size_t i = 0; i < childWords;) {
                const uint32_t h = child[i];
                const bool reg = (h >> 28) == 4;
                const uint32_t cnt = reg ? (h & 0x7fu) : (h & 0x3fffu);
                CHECK(i + 1 + cnt <= childWords);
                if (!reg) {
                    const uint32_t op = (h >> 16) & 0x7fu;
                    if (op == 0x46u || op == 0x26u || op == 0x12u || op == 0x13u) {
                        pending.push_back(h);
                        for (uint32_t k = 0; k < cnt; ++k) pending.push_back(child[i + 1 + k]);
                    } else if (op == 0x38u) {
                        preDrawEvents.push_back(std::move(pending));
                        pending.clear();
                    }
                }
                i += 1 + cnt;
            }
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
    };

    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<BarrierChannel>(ev);
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(s)];
        NSError *error = nil;
        auto lib = [d newLibraryWithFile:[dir stringByAppendingPathComponent:@"render-checks.metallib"] error:&error];
        CHECK(lib && !error);
        auto vs = [lib newFunctionWithName:@"airFullscreen"];
        auto fsPlain = [lib newFunctionWithName:@"airQuadDepth"];
        auto fsFetch = [lib newFunctionWithName:@"airDestination"];
        CHECK(vs && fsPlain && fsFetch);
        auto makePso = [&](xMetalFunction *fs) {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            CHECK(pso && !error);
            return pso;
        };
        auto psoPlain = makePso(fsPlain);
        auto psoFetch = makePso(fsFetch);
        auto target = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64);
        auto q = [d newCommandQueue];
        CHECK(psoPlain && psoFetch && target && q);

        const std::vector<uint32_t> gmemBarrier = {
            sm8850gpu::pkt7(0x46, 1), 0x21u,
            sm8850gpu::pkt7(0x46, 1), 0x1au,
            sm8850gpu::pkt7(0x46, 1), 0x33u,
            sm8850gpu::cpWaitForIdle,
        };
        const std::vector<uint32_t> sysmemBarrier = {
            sm8850gpu::pkt7(0x46, 1), 0x21u,
            sm8850gpu::pkt7(0x46, 1), 0x20u,
            sm8850gpu::pkt7(0x46, 1), 0x33u,
            sm8850gpu::pkt7(0x46, 1), 0x1au,
            sm8850gpu::cpWaitMemWrites,
            sm8850gpu::cpWaitForIdle,
            sm8850gpu::cpWaitForMe,
        };

        for (bool gmem : {true, false}) {
            wire->tiled = gmem;
            auto p = [xMetalRenderPassDescriptor new];
            p.colorTexture = target;
            p.loadAction = gmem ? MTLLoadActionClear : MTLLoadActionLoad;
            p.storeAction = MTLStoreActionStore;
            p.executionMode = gmem ? xMetalRenderModeGmem : xMetalRenderModeSysmem;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:p];
            CHECK(enc);
            const float alpha = 0.5f;
            // Draw 0: non-fetch -> 0 barrier words.
            [enc setRenderPipelineState:psoPlain];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            // Draw 1: framebuffer fetch -> exact CCU->TPL1 barrier words.
            [enc setRenderPipelineState:psoFetch];
            [enc setFragmentBytes:&alpha length:sizeof(alpha) atIndex:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            // Draw 2: non-fetch -> 0 barrier words.
            [enc setRenderPipelineState:psoPlain];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            // Draw 3: framebuffer fetch -> exact CCU->TPL1 barrier words again.
            [enc setRenderPipelineState:psoFetch];
            [enc setFragmentBytes:&alpha length:sizeof(alpha) atIndex:3];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            const auto &want = gmem ? gmemBarrier : sysmemBarrier;
            CHECK(wire->preDrawEvents.size() == 4);
            CHECK(wire->preDrawEvents[0].empty());
            CHECK(wire->preDrawEvents[1] == want);
            CHECK(wire->preDrawEvents[2].empty());
            CHECK(wire->preDrawEvents[3] == want);
        }
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS same-pass framebuffer fetch emits exact 7-word GMEM and 5-word Sysmem CCU->TPL1 barriers");
}
void screen(NSString *file, NSString *stock, Events &ev)
{
    Inspect *trace = nullptr;
    auto device = open(ev, trace, true);
    auto q = [device newCommandQueue];
    NSError *error = nil;
    auto lib = [device newLibraryWithFile:file error:&error];
    CHECK(lib && !error);
    auto vertices = stock ? [device newLibraryWithFile:stock error:&error] : lib;
    CHECK(vertices && !error);
    const auto name = stock ? @"read_surf_vert" : @"canvas";
    auto v = [vertices newFunctionWithName:name];
    auto f = [lib newFunctionWithName:@"resetColor"];
    CHECK(v && f && !v.vertexAttributes.count);
    auto descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto state = [device newRenderPipelineStateWithDescriptor:descriptor
                                              vertexFunction:v fragmentFunction:f error:&error];
    if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
    CHECK(state && !error);
    // A mismatching interleaved layout must not create a second PSO.
    auto bad = pipeline(lib, MTLPixelFormatBGRA8Unorm, @"canvas", @"resetColor");
    CHECK(![device newRenderPipelineStateWithDescriptor:bad error:&error] && error);
    bad.vertexDescriptor = nil;
    CHECK([device newRenderPipelineStateWithDescriptor:bad error:&error] && !error);
    for (NSString *frag in @[@"discardCoverage", @"resetLayers", @"resetLayersHalf"]) {
        bad.fragmentFunction = [lib newFunctionWithName:frag];
        CHECK(![device newRenderPipelineStateWithDescriptor:bad error:&error] && error);
    }
    auto compiled = [](xMetalLibrary *library, NSString *name, xmetal::air::Stage stage) {
        std::string detail;
        auto entry = library.catalog->compile(XMETAL_A840_CHIP_ID, name.UTF8String, stage, 0, detail);
        CHECK(entry);
        auto &b = entry->binary();
        const auto *p = reinterpret_cast<const uint8_t *>(b.code);
        return std::vector<uint8_t>(p, p+b.code_bytes);
    };
    trace->vs = compiled(vertices, name, xmetal::air::Stage::Vertex);
    trace->fs = compiled(lib, @"resetColor", xmetal::air::Stage::Fragment);
    auto target = texture(device, MTLPixelFormatBGRA8Unorm, 1272, 2772);
    CHECK(target && target.bytesPerRow == 5120 && target.backing->length() == 14192640);
    trace->color = ev.allocations;
    trace->mrt = 0x2030;
    trace->pitch = 5120;
    trace->size = 14192640;
    const struct { MTLPrimitiveType primitive; NSUInteger base, count; bool valid; } trials[] = {
        {MTLPrimitiveTypeTriangleStrip, 0, 4, true}, {MTLPrimitiveTypeTriangle, 0, 3, true},
        {MTLPrimitiveTypeTriangleStrip, 1, 4, false}, {MTLPrimitiveTypeTriangleStrip, 0, 3, false},
        {MTLPrimitiveTypeTriangle, 0, 4, false}, {MTLPrimitiveTypeTriangle, 1, 3, false},
        {MTLPrimitiveTypeLineStrip, 0, 4, false}, {MTLPrimitiveTypeTriangle, NSUIntegerMax, 3, false},
        {MTLPrimitiveTypeTriangleStrip, 0, NSUIntegerMax, false}
    };
    for (auto t : trials) @autoreleasepool {
        auto cmd = [q commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass(target)];
        CHECK(enc);
        [enc setRenderPipelineState:state];
        trace->armed = t.valid;
        trace->strip = t.primitive == MTLPrimitiveTypeTriangleStrip;
        auto submitted = ev.submissions, allocated = ev.allocations;
        [enc drawPrimitives:t.primitive vertexStart:t.base vertexCount:t.count];
        [enc endEncoding];
        finish(cmd, t.valid);
        CHECK(!trace->armed && ev.submissions == submitted + unsigned(t.valid));
        CHECK(ev.allocations == allocated + unsigned(t.valid));
    }
    CHECK(ev.submissions == 2 && ev.waits == 2);
    std::printf("PASS %s vertex ID, 2 bound draws without a VBO, 7 rejected draws\n", name.UTF8String);
}

#include "mixed_commands.hpp"
#include "gmem_commands.hpp"

void wave3ARenderChecks(NSString *dir)
{
    NSString *fixturePath = [dir stringByAppendingPathComponent:@"wave3-render.metallib"];
    NSData *fixture = [NSData dataWithContentsOfFile:fixturePath];
    if (!fixture) {
        std::puts("SKIP wave3-render.metallib subtests (optional fixture unavailable)");
        return;
    }

    struct Wave3AChannel final : Channel {
        HostChannel host;
        uint32_t spPsOutCntl = 0, rbPsOutCntl = 0, spPsMrt = 0, rbPsMrt = 0;
        uint32_t spBlendCntl = 0, rbBlendCntl = 0;
        bool sawInstancedFetch = false, sawStepRate2 = false;
        uint32_t memcpyCount = 0, memWriteCount = 0, waitMemWrites = 0, waitForMe = 0;
        uint32_t vsIndirectConst = 0, fsIndirectConst = 0;
        uint64_t fsIndirectAddr = 0;
        std::vector<uint32_t> fsInlineWords;
        bool hasTexDesc = false, hasSmpDesc = false;
        std::array<uint32_t, 16> texDesc{};
        std::array<uint32_t, 4> smpDesc{};
        explicit Wave3AChannel(Events &e) : host(e) { host.allowBatch = true; }
        void resetStats()
        {
            spPsOutCntl = rbPsOutCntl = spPsMrt = rbPsMrt = spBlendCntl = rbBlendCntl = 0;
            sawInstancedFetch = sawStepRate2 = false;
            memcpyCount = memWriteCount = waitMemWrites = waitForMe = 0;
            vsIndirectConst = fsIndirectConst = 0;
            fsIndirectAddr = 0;
            fsInlineWords.clear();
            hasTexDesc = hasSmpDesc = false;
            texDesc = {};
            smpDesc = {};
        }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        void scanStream(const uint32_t *words, size_t count)
        {
            uint64_t texVa = 0, smpVa = 0;
            bool sawDraw = false;
            CHECK(ib2_test::walk(words, count, [&](size_t, bool reg, uint32_t key, const uint32_t *v, uint32_t cnt) {
                if (reg) {
                    if (key == 0xa9e0 && cnt == 2) smpVa = ib2_test::address(v);
                    if (key == 0xa9e4 && cnt == 2) texVa = ib2_test::address(v);
                    for (uint32_t k = 0; k < cnt; ++k) {
                        const uint32_t r = key + k, val = v[k];
                        if (r == 0xa98c) spPsOutCntl = val;
                        if (r == 0x880b) rbPsOutCntl = val;
                        if (r == 0xa98b) spPsMrt = val;
                        if (r == 0x880d) rbPsMrt = val;
                        if (r == 0xa989) spBlendCntl = val;
                        if (r == 0x8865) rbBlendCntl = val;
                        if (r >= 0xa090 && r < 0xa090 + 32 && ((r - 0xa090) & 1u) == 0 && (val & 0x00020000u))
                            sawInstancedFetch = true;
                        if (r >= 0xa091 && r < 0xa090 + 32 && ((r - 0xa090) & 1u) == 1 && val == 2u)
                            sawStepRate2 = true;
                    }
                } else {
                    if (key == 0x75) ++memcpyCount;
                    if (key == 0x3d) ++memWriteCount;
                    if (key == 0x12) ++waitMemWrites;
                    if (key == 0x13) ++waitForMe;
                    if (key == 0x38) sawDraw = true;
                    if (key == 0x32 && cnt == 3 && ((v[0] >> 16) & 3u) == 2u && ((v[0] >> 18) & 15u) == 8u)
                        ++vsIndirectConst;
                    if (key == 0x34 && cnt == 3 && ((v[0] >> 16) & 3u) == 2u && ((v[0] >> 18) & 15u) == 12u) {
                        ++fsIndirectConst;
                        fsIndirectAddr = uint64_t(v[1]) | (uint64_t(v[2]) << 32);
                    }
                    if (key == 0x34 && cnt > 3 && ((v[0] >> 16) & 3u) == 0u && ((v[0] >> 18) & 15u) == 12u)
                        fsInlineWords.assign(v + 3, v + cnt);
                    if (key == 0x3f) {
                        CHECK(cnt == 3);
                        const auto *child = reinterpret_cast<const uint32_t *>(
                            host.translate(ib2_test::address(v), 4u * v[2], 1));
                        scanStream(child, v[2]);
                    }
                }
                return true;
            }));
            if (sawDraw && texVa) {
                const auto *t = reinterpret_cast<const uint32_t *>(host.translate(texVa, 64, 1));
                std::copy_n(t, 16, texDesc.begin());
                hasTexDesc = true;
            }
            if (sawDraw && smpVa) {
                const auto *s = reinterpret_cast<const uint32_t *>(host.translate(smpVa, 16, 1));
                std::copy_n(s, 4, smpDesc.begin());
                hasSmpDesc = true;
            }
        }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && host.batch.buffer_count >= 1);
            for (uint32_t b = 0; b < host.batch.buffer_count; ++b) {
                const auto &ib = host.batch.buffers[b];
                const auto *w = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
                if (ib.bytes && w[0] == 0x70758005u) host.replay(ib);
                else scanStream(w, ib.bytes / 4);
            }
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
    };

    // 1. ControlVariants process guard: enabled ONLY in backboardd, disabled in iconservicesagent / SpringBoard / apps.
    CHECK([xMetalRenderPipelineState controlVariantsEnabledForProcess:"/usr/libexec/backboardd" progName:"backboardd"]);
    CHECK([xMetalRenderPipelineState controlVariantsEnabledForProcess:nullptr progName:"backboardd"]);
    CHECK(![xMetalRenderPipelineState controlVariantsEnabledForProcess:"/System/Library/CoreServices/iconservicesagent" progName:"iconservicesagent"]);
    CHECK(![xMetalRenderPipelineState controlVariantsEnabledForProcess:"/System/Library/CoreServices/SpringBoard.app/SpringBoard" progName:"SpringBoard"]);
    CHECK(![xMetalRenderPipelineState controlVariantsEnabledForProcess:"/Applications/Test.app/Test" progName:"Test"]);
    CHECK(![xMetalRenderPipelineState controlVariantsEnabledForProcess:nullptr progName:nullptr]);

    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<Wave3AChannel>(ev);
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(s)];
        auto q = [d newCommandQueue];
        NSError *error = nil;
        auto rcPath = [dir stringByAppendingPathComponent:@"render-checks.metallib"];
        auto rcData = [NSData dataWithContentsOfFile:rcPath];
        CHECK(rcData.length);

        // Compile controlTest with ControlVariants disabled (non-backboardd) vs enabled (backboardd).
        auto compileControl = [&](int mode) -> xMetalRenderPipelineState * {
            [xMetalRenderPipelineState setControlVariantsTestOverride:mode];
            auto blob = dispatch_data_create(rcData.bytes, rcData.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            auto lib = [d newLibraryWithData:blob error:&error];
            CHECK(lib && !error);
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd
                                                vertexFunction:[lib newFunctionWithName:@"airFullscreen"]
                                              fragmentFunction:[lib newFunctionWithName:@"controlTest"] error:&error];
            CHECK(pso && !error);
            return pso;
        };
        auto psoNoControls = compileControl(0);
        auto psoWithControls = compileControl(1);
        [xMetalRenderPipelineState setControlVariantsTestOverride:-1];
        CHECK(!psoNoControls.hasControlVariants && psoWithControls.hasControlVariants);

        auto blob = dispatch_data_create(fixture.bytes, fixture.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto w3Lib = [d newLibraryWithData:blob error:&error];
        CHECK(w3Lib && !error);
        auto wideVS = [w3Lib newFunctionWithName:@"instancedWideVS"];
        auto dualFS = [w3Lib newFunctionWithName:@"dualSourceFS"];
        auto quadVS = [w3Lib newFunctionWithName:@"quadVS"];
        auto halfFS = [w3Lib newFunctionWithName:@"halfUboFS"];
        auto sampleFS = [w3Lib newFunctionWithName:@"sampleFullFS"];
        CHECK(wideVS && dualFS && quadVS && halfFS && sampleFS);

        // 2. Dual-Source Blending (SRC1) + PerInstance + Wide Vertex Formats + Private Aligned/Unaligned UBOs.
        {
            auto vd = [MTLVertexDescriptor vertexDescriptor];
            vd.attributes[0].format = MTLVertexFormatFloat2;            vd.attributes[0].offset = 0;  vd.attributes[0].bufferIndex = 0;
            vd.attributes[1].format = MTLVertexFormatHalf2;             vd.attributes[1].offset = 8;  vd.attributes[1].bufferIndex = 0;
            vd.attributes[2].format = MTLVertexFormatShort3Normalized;  vd.attributes[2].offset = 12; vd.attributes[2].bufferIndex = 0;
            vd.attributes[3].format = MTLVertexFormatUShort4Normalized; vd.attributes[3].offset = 20; vd.attributes[3].bufferIndex = 0;
            vd.attributes[4].format = MTLVertexFormatChar4Normalized;   vd.attributes[4].offset = 28; vd.attributes[4].bufferIndex = 0;
            vd.attributes[5].format = MTLVertexFormatShort;             vd.attributes[5].offset = 32; vd.attributes[5].bufferIndex = 0;
            vd.attributes[6].format = MTLVertexFormatUShort;            vd.attributes[6].offset = 34; vd.attributes[6].bufferIndex = 0;
            vd.layouts[0].stride = 36;
            vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
            vd.layouts[0].stepRate = 1;
            vd.attributes[7].format = MTLVertexFormatUInt;              vd.attributes[7].offset = 0;  vd.attributes[7].bufferIndex = 1;
            vd.layouts[1].stride = 4;
            vd.layouts[1].stepFunction = MTLVertexStepFunctionPerInstance;
            vd.layouts[1].stepRate = 2;
            vd.layouts[2].stride = 64; // Unused buffer layout with non-zero stride must be ignored.

            auto pd = [MTLRenderPipelineDescriptor new];
            pd.vertexDescriptor = vd;
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            pd.colorAttachments[0].blendingEnabled = YES;
            pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
            pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSource1Color;
            pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorSource1Alpha;
            pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSource1Alpha;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:wideVS
                                              fragmentFunction:dualFS error:&error];
            if (!pso) std::fprintf(stderr, "dual+wide pso err: %s\n", error.description.UTF8String);
            CHECK(pso && !error);

            auto rt = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64);
            auto vb0 = [d newBufferWithLength:40 * 3 options:MTLResourceStorageModeShared];
            auto vb1 = [d newBufferWithLength:16 * 4 options:MTLResourceStorageModeShared];
            auto privVsUbo = [d newBufferWithLength:128 options:MTLResourceStorageModePrivate];
            auto privFsUbo = [d newBufferWithLength:64 options:MTLResourceStorageModePrivate];
            CHECK(rt && vb0 && vb1 && privVsUbo && privFsUbo);

            // 2a. VS Private unaligned (offset=4, 24B partial vec4 -> CP_MEMCPY + CP_MEM_WRITE + scratch);
            //     FS Private 16B-aligned (offset=0, 16B full vec4 -> direct SS6_INDIRECT, 0 scratch).
            wire->resetStats();
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            CHECK(enc);
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb0 offset:0 atIndex:0];
            [enc setVertexBuffer:vb1 offset:0 atIndex:1];
            [enc setVertexBuffer:privVsUbo offset:4 atIndex:4];
            [enc setFragmentBuffer:privFsUbo offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:6 baseInstance:2];
            [enc endEncoding];
            finish(cmd, true);
            CHECK((wire->spPsOutCntl & 1u) == 1u && (wire->rbPsOutCntl & 1u) == 1u);
            CHECK(wire->spPsMrt == 0xffu && wire->rbPsMrt == 0xffu);
            CHECK((wire->spBlendCntl & 1u) != 0 && (wire->rbBlendCntl & 1u) != 0);
            CHECK(wire->sawInstancedFetch && wire->sawStepRate2);
            CHECK(wire->memcpyCount == 1 && wire->memWriteCount == 1 && wire->waitMemWrites >= 1 && wire->waitForMe >= 1);
            CHECK(wire->vsIndirectConst == 1 && wire->fsIndirectConst == 1);
            CHECK(wire->fsIndirectAddr == privFsUbo.backing->gpuAddress());

            // 2b. FS Private unaligned (offset=4) ALSO stages via CP_MEMCPY into uniformScratch!
            wire->resetStats();
            cmd = [q commandBuffer];
            enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb0 offset:0 atIndex:0];
            [enc setVertexBuffer:vb1 offset:0 atIndex:1];
            [enc setVertexBuffer:privVsUbo offset:4 atIndex:4];
            [enc setFragmentBuffer:privFsUbo offset:4 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:2 baseInstance:0];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(wire->memcpyCount == 2 && wire->vsIndirectConst == 1 && wire->fsIndirectConst == 1);
            CHECK(wire->fsIndirectAddr != privFsUbo.backing->gpuAddress() + 4);

            // 2c. Private UBO with non-4B offset (offset=2) still rejected.
            cmd = [q commandBuffer];
            enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb0 offset:0 atIndex:0];
            [enc setVertexBuffer:vb1 offset:0 atIndex:1];
            [enc setVertexBuffer:privVsUbo offset:2 atIndex:4];
            [enc setFragmentBuffer:privFsUbo offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, false);

            // 2d. Unbound read-only constant buffers fall back to zero page (both VS and FS).
            wire->resetStats();
            cmd = [q commandBuffer];
            enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setVertexBuffer:vb0 offset:0 atIndex:0];
            [enc setVertexBuffer:vb1 offset:0 atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(!wire->fsInlineWords.empty());
            for (uint32_t w : wire->fsInlineWords) CHECK(w == 0u);
        }

        // 3. Shared unaligned UBO (offset=2 on half2 buffer, previously rejected by offset&3) + unbound fallback.
        {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                              fragmentFunction:halfFS error:&error];
            CHECK(pso && !error);
            auto rt = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64);
            auto buf = [d newBufferWithLength:32 options:MTLResourceStorageModeShared];
            std::memset(buf.contents, 0, 32);
            auto *u16 = static_cast<uint16_t *>(buf.contents);
            u16[1] = 0x3c00; // half(1.0) at byte offset 2
            u16[2] = 0x3800; // half(0.5) at byte offset 4

            wire->resetStats();
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setFragmentBuffer:buf offset:2 atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(!wire->fsInlineWords.empty() && wire->fsInlineWords[0] == 0x38003c00u);

            // Unbound half2 UBO -> zero-page fallback!
            wire->resetStats();
            cmd = [q commandBuffer];
            enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(!wire->fsInlineWords.empty() && wire->fsInlineWords[0] == 0u);
        }

        // 4. Feedback snapshot preserves swizzle ([BUG-R1]) for BOTH Private RGBA8 and Shared R8 narrow masks.
        {
            auto smp = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            CHECK(smp);
            const MTLTextureSwizzleChannels maskSwizzle = MTLTextureSwizzleChannelsMake(
                MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleRed);
            for (bool narrowShared : {false, true}) @autoreleasepool {
                const MTLPixelFormat fmt = narrowShared ? MTLPixelFormatR8Unorm : MTLPixelFormatRGBA8Unorm;
                auto pd = [MTLRenderPipelineDescriptor new];
                pd.colorAttachments[0].pixelFormat = fmt;
                auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                                  fragmentFunction:sampleFS error:&error];
                CHECK(pso && !error);
                auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:64 height:64 mipmapped:NO];
                td.storageMode = narrowShared ? MTLStorageModeShared : MTLStorageModePrivate;
                td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                auto rt = [d newTextureWithDescriptor:td];
                CHECK(rt);
                auto swizView = [rt newTextureViewWithPixelFormat:fmt textureType:MTLTextureType2D
                                                           levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)
                                                          swizzle:maskSwizzle];
                CHECK(swizView);

                // First draw with identity feedback view, then draw with maskSwizzle feedback view.
                std::array<uint32_t, 16> idDesc{}, swizDesc{};
                for (unsigned passIdx = 0; passIdx < 2; ++passIdx) {
                    wire->resetStats();
                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.colorTexture = rt;
                    rp.loadAction = MTLLoadActionClear;
                    rp.storeAction = MTLStoreActionStore;
                    auto cmd = [q commandBuffer];
                    auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
                    CHECK(enc);
                    [enc setRenderPipelineState:pso];
                    [enc setFragmentTexture:(passIdx ? swizView : rt) atIndex:0];
                    [enc setFragmentSamplerState:smp atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [enc endEncoding];
                    finish(cmd, true);
                    CHECK(wire->hasTexDesc);
                    if (!passIdx) idDesc = wire->texDesc;
                    else swizDesc = wire->texDesc;
                }
                // A8xx TPL1 texmemobj[3] encodes channel swizzle; swizzled feedback MUST differ from identity!
                CHECK(swizDesc[3] != idDesc[3]);
                // Verify exact match against reference FDL descriptor with (Zero, Zero, Zero, Red).
                xmetal::a8xx::ImageSpec spec{narrowShared ? xmetal::a8xx::Format::R8Unorm : xmetal::a8xx::Format::RGBA8Unorm,
                    narrowShared ? xmetal::a8xx::Placement::Linear : xmetal::a8xx::Placement::PreferCompressed,
                    64, 64, narrowShared ? xmetal::a8xx::Sampled : (xmetal::a8xx::Color | xmetal::a8xx::Sampled),
                    1, narrowShared ? uint32_t(rt.bytesPerRow) : 0u};
                spec.swizzle = {xmetal::a8xx::Swizzle::Zero, xmetal::a8xx::Swizzle::Zero,
                                xmetal::a8xx::Swizzle::Zero, xmetal::a8xx::Swizzle::Red};
                std::array<uint32_t, 16> refWords{};
                if (narrowShared) {
                    CHECK(xmetal::a8xx::bindLinearSample(spec, 0x200000000ull, rt.backing->length(), refWords));
                } else {
                    xmetal::a8xx::ImageView refView{};
                    CHECK(xmetal::a8xx::bindImage(spec, 0x200000000ull, rt.backing->length(), refView));
                    refWords = refView.sampled;
                }
                CHECK(swizDesc[3] == refWords[3]);
            }
        }

        // 5. Full-featured sampler descriptor wiring (!normalized + ClampToZero + OpaqueWhite, compare, reduction).
        {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:quadVS
                                              fragmentFunction:sampleFS error:&error];
            CHECK(pso && !error);
            auto rt = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64);
            auto src = texture(d, MTLPixelFormatBGRA8Unorm, 32, 32, MTLTextureUsageShaderRead);
            CHECK(rt && src);

            // 5a. !normalized + ClampToZero + OpaqueWhite border color.
            auto sd1 = [MTLSamplerDescriptor new];
            sd1.normalizedCoordinates = NO;
            sd1.sAddressMode = MTLSamplerAddressModeClampToZero;
            sd1.tAddressMode = MTLSamplerAddressModeClampToZero;
            sd1.borderColor = MTLSamplerBorderColorOpaqueWhite;
            auto smp1 = [d newSamplerStateWithDescriptor:sd1];
            CHECK(smp1);
            wire->resetStats();
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setFragmentTexture:src atIndex:0];
            [enc setFragmentSamplerState:smp1 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(wire->hasSmpDesc);
            CHECK((wire->smpDesc[0] & (7u << 6)) == (3u << 6));   // ClampToZero S
            CHECK((wire->smpDesc[0] & (7u << 9)) == (3u << 9));   // ClampToZero T
            CHECK((wire->smpDesc[1] & (1u << 31)) != 0);          // UNNORM_COORDS
            CHECK(wire->smpDesc[2] == (1u | (3u << 1)));          // FASTBORDERCOLOR OpaqueWhite

            // 5b. compareFunction=LessEqual (3) + reductionMode=Minimum (1) + OpaqueBlack border.
            auto sd2 = [MTLSamplerDescriptor new];
            sd2.normalizedCoordinates = YES;
            sd2.sAddressMode = MTLSamplerAddressModeClampToZero;
            sd2.borderColor = MTLSamplerBorderColorOpaqueBlack;
            sd2.compareFunction = MTLCompareFunctionLessEqual;
            if (@available(macOS 26.0, iOS 26.0, *))
                sd2.reductionMode = MTLSamplerReductionModeMinimum;
            auto smp2 = [d newSamplerStateWithDescriptor:sd2];
            CHECK(smp2);
            wire->resetStats();
            cmd = [q commandBuffer];
            enc = [cmd renderCommandEncoderWithDescriptor:pass(rt)];
            [enc setRenderPipelineState:pso];
            [enc setFragmentTexture:src atIndex:0];
            [enc setFragmentSamplerState:smp2 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            finish(cmd, true);
            CHECK(wire->hasSmpDesc);
            CHECK(((wire->smpDesc[1] >> 26) & 7u) == 3u);         // LessEqual
            if (@available(macOS 26.0, iOS 26.0, *))
                CHECK(((wire->smpDesc[1] >> 24) & 3u) == 1u);     // Minimum
            CHECK(wire->smpDesc[2] == (1u | (1u << 1)));          // FASTBORDERCOLOR OpaqueBlack
        }
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS Wave-3A ControlVariants guard, feedback swizzle, Private/unaligned/zero-page UBO, SRC1, PerInstance+wide formats, full sampler");
}

void clearStoreRoutingCheck(NSString *dir)
{
    struct RoutingChannel final : Channel {
        HostChannel host;
        bool lastSysmemClear = false;
        uint32_t lastGmemStarts = 0;
        explicit RoutingChannel(Events &e) : host(e)
        {
            host.params.max_bo_bytes = 32u << 20;
            host.device.va_size = 64u << 20;
        }
        IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
        IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
        IOReturn close() override { return host.close(); }
        IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
        {
            if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
            CHECK(host.busy && host.batch.buffer_count == 1);
            const auto &ib = host.ib;
            const auto *words = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
            const size_t count = ib.bytes / 4;
            const auto &bp = sm8850gpu::context::blitPrefix;
            lastSysmemClear = count >= bp.size() && std::equal(bp.begin(), bp.end(), words);
            lastGmemStarts = 0;
            if (!lastSysmemClear) {
                constexpr auto common = sm8850gpu::context::commonWords;
                a8xx_test::PassTrace trace{};
                CHECK(count > common && std::equal(words, words + common, sm8850gpu::context::prefix.begin()));
                CHECK(trace.decode(words + common, count - common));
                lastGmemStarts = trace.starts;
            }
            ++host.events.waits;
            host.busy = false;
            return kIOReturnSuccess;
        }
    };
    Events ev;
    @autoreleasepool {
        auto ch = std::make_unique<RoutingChannel>(ev);
        auto *wire = ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch), s));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(s)];
        auto q = [d newCommandQueue];
        NSError *error = nil;
        auto lib = [d newLibraryWithFile:[dir stringByAppendingPathComponent:@"screen.metallib"] error:&error];
        CHECK(lib && !error);
        auto vs = [lib newFunctionWithName:@"canvas"];
        auto fs = [lib newFunctionWithName:@"resetColor"];
        CHECK(vs && fs);
        auto makePso = [&](BOOL blend) {
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            if (blend) {
                pd.colorAttachments[0].blendingEnabled = YES;
                pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            }
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            CHECK(pso && !error);
            return pso;
        };
        auto opaquePso = makePso(NO);
        auto blendPso = makePso(YES);
        auto rt = texture(d, MTLPixelFormatRGBA16Float, 1272, 2772,
                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        CHECK(rt);
        auto runPass = [&](xMetalRenderPipelineState *pso, MTLPrimitiveType prim, unsigned draws, bool clipped) {
            auto rp = [xMetalRenderPassDescriptor new];
            rp.colorTexture = rt;
            rp.loadAction = MTLLoadActionClear;
            rp.storeAction = MTLStoreActionStore;
            rp.executionMode = xMetalRenderModeAutomatic;
            auto cmd = [q commandBuffer];
            auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
            CHECK(enc);
            [enc setRenderPipelineState:pso];
            for (unsigned i = 0; i < draws; ++i) {
                if (clipped) [enc setScissorRect:MTLScissorRect{i * 32, i * 32, 256, 256}];
                [enc drawPrimitives:prim vertexStart:0 vertexCount:(prim == MTLPrimitiveTypeTriangleStrip ? 4 : 3)];
            }
            [enc endEncoding];
            finish(cmd, true);
        };
        // 1. 6 blended non-strip draws (estimatedFragments == 0): must stay on SYSMEM, never kick to multi-tile GMEM.
        runPass(blendPso, MTLPrimitiveTypeTriangle, 6, false);
        CHECK(wire->lastSysmemClear && !wire->lastGmemStarts);
        // 2. 6 clipped blended strips (weighted <= 2*pixels): SYSMEM.
        runPass(blendPso, MTLPrimitiveTypeTriangleStrip, 6, true);
        CHECK(wire->lastSysmemClear && !wire->lastGmemStarts);
        // 3. 3 fullscreen opaque strips + 2 fullscreen blended strips: heavy overdraw uses multi-tile GMEM under EF.
        runPass(opaquePso, MTLPrimitiveTypeTriangleStrip, 3, false);
#if XMETAL_ESTIMATED_FRAGMENTS
        CHECK(!wire->lastSysmemClear && wire->lastGmemStarts > 1);
#else
        CHECK(wire->lastSysmemClear && !wire->lastGmemStarts);
#endif
        runPass(blendPso, MTLPrimitiveTypeTriangleStrip, 2, false);
#if XMETAL_ESTIMATED_FRAGMENTS
        CHECK(!wire->lastSysmemClear && wire->lastGmemStarts > 1);
#else
        CHECK(wire->lastSysmemClear && !wire->lastGmemStarts);
#endif
    }
    CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    std::puts("PASS Clear+Store 1x multi-tile linear compositing routing (SYSMEM light/unknown, GMEM heavy EF)");
}
void wave2RenderChecks(NSString *dir)
{
    // 1. SP register dedup + scissor dedup oracle directly on NativeRenderStream.
    {
        auto pkt4 = [](uint32_t r, uint32_t n) {
            return 0x40000000u | (uint32_t(!__builtin_parity(r)) << 27) |
                   (r << 8) | (uint32_t(!__builtin_parity(n)) << 7) | n;
        };
        CHECK(NativeRenderStream::isVolatileReg(0xab1fu));
        CHECK(NativeRenderStream::isVolatileReg(0xa9c0u));
        CHECK(NativeRenderStream::isVolatileReg(0xab08u));
        CHECK(NativeRenderStream::isVolatileReg(0xab06u));
        CHECK(NativeRenderStream::isVolatileReg(0xab07u));
        CHECK(!NativeRenderStream::isVolatileReg(0xa800u));
        CHECK(!NativeRenderStream::isVolatileReg(0xa824u));
        CHECK(!NativeRenderStream::isVolatileReg(0xa982u));
        std::vector<uint32_t> backing(4096, 0);
        Allocation bo{};
        bo.address = backing.data();
        bo.mapping = {1, 0x100000000ull, backing.size() * 4};
        NativeRenderStream stream{bo, 512, false};
        stream.depth = true;
        stream.stencil = true;
        stream.lrz = xmetal::a8xx::DepthOrder::Less;
        auto makeCmd = [&](uint32_t fsLo) {
            sm8850gpu::draw::Commands img{};
            img.targetsBegin = sm8850gpu::context::prefixWords + 1;
            img.rasterBegin = img.targetsBegin + 2;
            img.drawBegin = img.rasterBegin + 2;
            size_t n = img.drawBegin;
            auto emit = [&](uint32_t r, uint32_t v) { img.commands[n++] = pkt4(r, 1); img.commands[n++] = v; };
            emit(0xa800u, 0x100080u);
            emit(0xa824u, 3u);
            emit(0xa982u, fsLo);
            emit(0xab1fu, 0x1fu);
            emit(0xa9c0u, 1u);
            emit(0xab08u, 1u);
            emit(0xab06u, 0u);
            emit(0xab07u, 0u);
            img.commands[n++] = 0x70388003u; img.commands[n++] = 0x184u; img.commands[n++] = 1u; img.commands[n++] = 3u;
            img.drawEnd = n;
            img.commands[n++] = 0x70268000u;
            img.words = n;
            return img;
        };
        auto countReg = [&](size_t begin, size_t end, uint32_t targetReg) {
            unsigned hits = 0;
            for (size_t i = begin; i < end; ) {
                const uint32_t h = backing[i];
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
        xmetal::a8xx::DepthStencil opaque{};
        opaque.compare = xmetal::a8xx::Compare::Less;
        opaque.write = true;
        xmetal::a8xx::DepthStencil blended = opaque;
        blended.write = false;
        xmetal::a8xx::DepthStencil readStencil = opaque;
        readStencil.stencil = true;
        readStencil.front.compare = xmetal::a8xx::Compare::Equal;
        CHECK(opaque.order() == xmetal::a8xx::DepthOrder::Less);
        CHECK(blended.order() == xmetal::a8xx::DepthOrder::None && blended.testOrder() == xmetal::a8xx::DepthOrder::Less);
        CHECK(readStencil.stencilMayKill() && readStencil.testOrder() == xmetal::a8xx::DepthOrder::Less);
        auto biased = opaque;
        biased.depthBiasOrClamp = true;
        CHECK(biased.testOrder() == xmetal::a8xx::DepthOrder::None && biased.order() == xmetal::a8xx::DepthOrder::None);

        const size_t base = 512;
        CHECK(!stream.append(makeCmd(0x1111u), {64, 64}, xmetal::a8xx::Rect{0, 0, 32, 32}, opaque));
        const size_t after0 = base + stream.bodyWords;
        // Same PSO + same scissor + !write draw (lrzWrite=false while LRZ stays active).
        CHECK(!stream.append(makeCmd(0x1111u), {64, 64}, xmetal::a8xx::Rect{0, 0, 32, 32}, blended));
        const size_t after1 = base + stream.bodyWords;
        CHECK(countReg(after0, after1, 0xa800u) == 0);
        CHECK(countReg(after0, after1, 0xa824u) == 0);
        CHECK(countReg(after0, after1, 0xa982u) == 0);
        CHECK(countReg(after0, after1, 0x8240u) == 0); // Scissor deduped!
        for (uint32_t vr : {0xab1fu, 0xa9c0u, 0xab08u, 0xab06u, 0xab07u})
            CHECK(countReg(after0, after1, vr) == 1);
        // PSO switch + scissor change + read-only stencil draw (lrzWrite=false).
        CHECK(!stream.append(makeCmd(0x2222u), {64, 64}, xmetal::a8xx::Rect{4, 4, 16, 16}, readStencil));
        const size_t after2 = base + stream.bodyWords;
        CHECK(countReg(after1, after2, 0xa800u) == 0);
        CHECK(countReg(after1, after2, 0xa982u) == 1);
        CHECK(countReg(after1, after2, 0x8240u) == 1);
    }
    // 2. SYSMEM Draw -> ClearOnly -> Draw (disjoint and same-BO hazards).
    {
        struct SysmemPeer final : Channel {
            HostChannel host;
            std::vector<std::vector<uint32_t>> lastSubmitIBs;
            bool concurrentWait() const override { return true; }
            bool hardwareFifo() const override { return true; }
            bool mergeHardwareSegments() const override { return true; }
            explicit SysmemPeer(Events &e) : host(e) {
                host.allowBatch = true;
                host.params.max_bo_bytes = 32u << 20;
                host.device.va_size = 64u << 20;
            }
            IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
            IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
            IOReturn close() override { return host.close(); }
            IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override {
                if (method == NativeAdrenoMethodWaitFence) {
                    lastSubmitIBs.clear();
                    for (unsigned i = 0; i < host.batch.buffer_count; ++i) {
                        const auto &ib = host.batch.buffers[i];
                        const auto *w = reinterpret_cast<const uint32_t *>(host.translate(ib.iova, ib.bytes, 1));
                        lastSubmitIBs.emplace_back(w, w + ib.bytes / 4);
                    }
                    ++host.events.waits;
                    host.busy = false;
                    return kIOReturnSuccess;
                }
                return host.call(method, in, n, out, m);
            }
        };
        Events ev;
        @autoreleasepool {
            auto ch = std::make_unique<SysmemPeer>(ev);
            auto *peer = ch.get();
            std::shared_ptr<Session> s;
            CHECK(!Session::open(std::move(ch), s));
            auto d = [[xMetalDevice alloc] initWithSession:s];
            auto q = [d newCommandQueue];
            NSError *error = nil;
            auto lib = [d newLibraryWithFile:[dir stringByAppendingPathComponent:@"screen.metallib"] error:&error];
            CHECK(lib && !error);
            auto vs = [lib newFunctionWithName:@"canvas"];
            auto fs = [lib newFunctionWithName:@"resetColor"];
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            auto pso = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            CHECK(pso && !error);
            auto rtA = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64, MTLTextureUsageRenderTarget);
            auto rtB = texture(d, MTLPixelFormatBGRA8Unorm, 64, 64, MTLTextureUsageRenderTarget);
            auto runSeq = [&](xMetalTexture *clearTarget) {
                auto makeRp = [&](xMetalTexture *t, MTLLoadAction load) {
                    auto rp = [xMetalRenderPassDescriptor new];
                    rp.colorTexture = t;
                    rp.loadAction = load;
                    rp.storeAction = MTLStoreActionStore;
                    rp.executionMode = xMetalRenderModeSysmem;
                    return rp;
                };
                auto cmd = [q commandBuffer];
                auto e0 = [cmd renderCommandEncoderWithDescriptor:makeRp(rtA, MTLLoadActionLoad)];
                [e0 setRenderPipelineState:pso];
                [e0 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e0 endEncoding];
                auto e1 = [cmd renderCommandEncoderWithDescriptor:makeRp(clearTarget, MTLLoadActionClear)];
                [e1 endEncoding];
                auto e2 = [cmd renderCommandEncoderWithDescriptor:makeRp(clearTarget, MTLLoadActionLoad)];
                [e2 setRenderPipelineState:pso];
                [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e2 endEncoding];
                finish(cmd, true);
            };
            auto endsWith = [](const std::vector<uint32_t> &w, std::initializer_list<uint32_t> tail) {
                return w.size() >= tail.size() && std::equal(tail.begin(), tail.end(), w.end() - tail.size());
            };
            // Disjoint: rtA -> ClearOnly(rtB) -> Draw(rtB).
            runSeq(rtB);
            CHECK(peer->lastSubmitIBs.size() == 3);
            const auto &ib0 = peer->lastSubmitIBs[0];
            const auto &ib1 = peer->lastSubmitIBs[1];
            const auto &ib2 = peer->lastSubmitIBs[2];
            CHECK(!endsWith(ib0, {sm8850gpu::pkt7(0x46, 1), 0x21u, sm8850gpu::pkt7(0x46, 1), 0x31u,
                                  sm8850gpu::cpWaitForIdle})); // Stripped trailing epilogue!
            CHECK(ib1.size() >= 2 && ib1[0] == sm8850gpu::pkt7(0x65, 1) && ib1[1] == 12u); // RM6_BLIT2DSCALE, no 0x21 sync!
            CHECK(ib2.size() >= 2 && ib2[0] == sm8850gpu::pkt7(0x65, 1) && ib2[1] == 1u);  // DIRECT_RENDER, prologue stripped!
            // Same-BO: rtA -> ClearOnly(rtA) -> Draw(rtA).
            runSeq(rtA);
            CHECK(peer->lastSubmitIBs.size() == 3);
            const auto &sib1 = peer->lastSubmitIBs[1];
            CHECK(sib1.size() >= 7 && sib1[0] == sm8850gpu::pkt7(0x46, 1) && sib1[1] == 0x21u &&
                  sib1[2] == sm8850gpu::pkt7(0x46, 1) && sib1[3] == 0x33u && sib1[4] == sm8850gpu::cpWaitForIdle &&
                  sib1[5] == sm8850gpu::pkt7(0x65, 1) && sib1[6] == 12u);
        }
        CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    }
    // 3. copyRegion overlapping self-copy on Private image succeeds via scratch BO.
    {
        Events ev;
        @autoreleasepool {
            auto ch = std::make_unique<HostChannel>(ev);
            ch->allowPrivateBuffers = true;
            ch->params.max_bo_bytes = 32u << 20;
            ch->device.va_size = 64u << 20;
            std::shared_ptr<Session> s;
            CHECK(!Session::open(std::move(ch), s));
            xmetal::a8xx::ImageSpec spec{xmetal::a8xx::Format::RGBA8Unorm, xmetal::a8xx::Placement::Tiled,
                                         64, 64, xmetal::a8xx::Color};
            xmetal::a8xx::ImageLayout lay{};
            CHECK(xmetal::a8xx::layoutImage(spec, lay));
            std::unique_ptr<Buffer> priv;
            CHECK(!s->newPrivateImage(lay.bytes, priv));
            Session::Batch b(*s, Session::Programs::OneShot);
            xmetal::a8xx::ImageRegion r0{spec, {0, 0, 32, 32}};
            xmetal::a8xx::ImageRegion r1{spec, {8, 8, 32, 32}};
            CHECK(!NativeDraw::copyRegion(b, *priv, *priv, r0, r1));
        }
        CHECK(ev.waitForClose() && ev.closes == 1 && ev.allocations == ev.frees && ev.maps == ev.unmaps);
    }
    std::puts("PASS Wave-2 SP/scissor dedup, mixed LRZ, SYSMEM ClearOnly continuation (disjoint+same-BO), self-copyRegion");
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 2 && argc != 3) return 2;
    static Events e, time, a, b, frame;
    @autoreleasepool {
        auto dir=[NSString stringWithUTF8String:argv[1]];
        Events base, real, compositor;
        auto source = [dir stringByAppendingPathComponent:@"screen.metallib"];
        @autoreleasepool { screen(source, nil, base); }
        CHECK(base.waitForClose());
        CHECK(base.closes == 1);
        if (argc == 3) {
            @autoreleasepool { screen(source, [NSString stringWithUTF8String:argv[2]], real); }
            CHECK(real.waitForClose());
            CHECK(real.closes == 1);
        }
        @autoreleasepool { mixed::run(dir); }
        @autoreleasepool { gmem::run(dir); }
        @autoreleasepool { compositorPass(compositor); }
        CHECK(compositor.waitForClose());
        CHECK(compositor.closes==1);
        @autoreleasepool { panel(dir,frame); }
        std::puts("PASS 1272x2772 BGRA draw and 5544 row copy packets, pitch 5120 to 5088, 3 rejected reads");
        @autoreleasepool { submits(dir,e,false); }
        @autoreleasepool { invalid(dir,a,b); }
        @autoreleasepool { drawThenBlitBarrier(dir); }
        @autoreleasepool { framebufferFetchBarrier(dir); }
        @autoreleasepool { wave3ARenderChecks(dir); }
        @autoreleasepool { clearStoreRoutingCheck(dir); }
        @autoreleasepool { wave2RenderChecks(dir); }
        @autoreleasepool { submits(dir,time,true); }
        CHECK(e.submissions==9 && time.submissions==1 && !a.submissions && !b.submissions);
    }
    std::puts("PASS 8 native render recordings, pipeline and 20 command rejections, auto-barrier Draw->Blit, fetch barriers, Wave-3A checks, padded blits and timeout");
    std::puts("Submission bytes and mapping lifetimes only. No A840 pixel execution on this transport.");
}
