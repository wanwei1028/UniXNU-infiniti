// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalTile.h"
#include "../NativeAdrenoFlexABI.hpp"
#import "../RecordedWork.hpp"
#import "../xMetalIOSurface.h"
#import "system_surface_fixture.hpp"
#include "../NativeCompute.hpp"
#include "../NativeInline.hpp"
#include "../NativeAllocation.hpp"
#include "HostChannel.hpp"
#include "A840Texture.hpp"
#include <algorithm>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace cs = sm8850gpu::compute;
namespace air = xmetal::air;

@interface xMetalDevice (TileTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (Session *)session;
@end

namespace {
constexpr auto bgra=MTLPixelFormatBGRA8Unorm, rgba=MTLPixelFormatRGBA8Unorm;
constexpr auto readColor=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
constexpr auto writeColor=MTLTextureUsageShaderWrite;
constexpr uint64_t handle=UINT64_C(0x100000044);

struct Capture final : Channel {
    HostChannel host;
    unsigned scale=1, w=0, h=0, dw=0, dh=0, imports=0, released=0;
    uint64_t source=0,destination=0,program=0;
    air::TileArguments expected{};
    IOSurfaceRef surface=nullptr;
    bool wc=false, timeout=false, failCpuUnmap=false;
    explicit Capture(Events &events, bool writeCombined) : host(events),wc(writeCombined)
    {
        if (wc) host.params.flags&=~NativeAdrenoParamsImportRwCoherent;
        else host.params.flags|=NativeAdrenoParamsImportRwCoherent;
    }
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t len,void *out,size_t n) override
    {
        auto input=[&](auto &a){CHECK(in && len==sizeof(a));std::memcpy(&a,in,len);};
        auto reply=[&](auto a){CHECK(out && n==sizeof(a));std::memcpy(out,&a,n);};
        if (method==NativeAdrenoMethodBoCpuUnmap && failCpuUnmap) return kIOReturnIOError;
        if (method==NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport a{}; input(a);
            CHECK(surface && IOSurfaceIsInUse(surface) &&
                  a.address==uintptr_t(IOSurfaceGetBaseAddress(surface)) && a.bytes==IOSurfaceGetAllocSize(surface));
            ++imports;
            reply(NativeAdrenoAbiBoAllocReply{handle});
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap a{}; input(a);
            if (a.handle==handle) {
                CHECK(a.permissions==3 && a.writeback==unsigned(!wc) && a.shareability==(wc?2u:3u));
                CHECK(a.reserved==(wc?xmetal::driver::abi::MapRequireWriteCombinedImport:
                                      xmetal::driver::abi::MapRequireWritableCoherentImport));
                reply(NativeAdrenoAbiBoMapReply{a.iova});
                return kIOReturnSuccess;
            }
        }
        if (method==NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree a{}; input(a);
            if (a.handle==handle) {
                CHECK(surface && IOSurfaceIsInUse(surface) && !host.busy && !n);
                ++released;
                return kIOReturnSuccess;
            }
        }
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,len,out,n);
        NativeAdrenoAbiWaitFence request{}; input(request);
        CHECK(!out && !n && host.busy && request.fence==host.events.submissions && request.timeout_ns);
        CHECK(host.batch.buffer_count==1 && host.ib.bytes==cs::tileIBWords*4);
        const auto &ib=host.ib;
        auto &code=host.program(ib,0xa9b3);
        program=code.va;
        CHECK(code.permissions==1 && !code.mapped && !code.leased);
        const auto *cmd=static_cast<const uint32_t *>(host.bo(ib.handle).data);
        const auto &prefix=sm8850gpu::context::prefix;
        CHECK(std::equal(prefix.begin(),prefix.end(),cmd));
        const auto *end=cmd+cs::tileIBWords;
        CHECK(end[-7]==w/scale/8 && end[-6]==h/scale/8 && end[-5]==1);
        const auto &table=host.bo(ib.handle-1);
        const auto *p=static_cast<const uint32_t *>(table.data);
        CHECK(table.permissions==1 && p[60]==expected.x && p[61]==expected.y &&
              p[62]==expected.gain && !p[63]);
        const auto *ubo=std::find(cmd,end,sm8850gpu::pkt7(0x34,5));
        CHECK(end-ubo>=6 && ubo[1]==((2u<<14)|(13u<<18)|(1u<<22)) && !ubo[2] && !ubo[3]);
        CHECK((ubo[4]|(uint64_t(ubo[5]&0x1ffff)<<32))==table.va+240 && (ubo[5]>>17)==1);
        auto verify=[&](const uint32_t *a,uint64_t address,unsigned width,unsigned height) {
            CHECK((a[0] | uint64_t(a[1]&0x1ffff)<<32)==address && a[2]==(width|(height<<15)));
            CHECK((a[6]&0xffffff)==((width+15)&~15u)*32 && host.translate(address,4,3));
        };
        verify(p,source,w,h);
        verify(p+32,destination,dw,dh);
        CHECK(std::all_of(p+16,p+32,[](auto word){return !word;}));
        ++host.events.waits;
        if (timeout) return kIOReturnTimeout;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

xMetalDevice *device(Events &ev,Capture *&out,bool wc=false,bool mismatch=false)
{
    auto channel=std::make_unique<Capture>(ev,wc);
    out=channel.get();
    if (mismatch) channel->host.device.ubwc_version^=1;
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(channel),s));
    return [[xMetalDevice alloc] initWithSession:std::move(s)];
}

xMetalLibrary *library(xMetalDevice *d,NSData *data)
{
    auto input=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error=nil;
    auto lib=[d newLibraryWithData:input error:&error];
    CHECK(lib && !error);
    return lib;
}

xMetalTexture *texture(xMetalDevice *d,MTLPixelFormat fmt,unsigned w,unsigned h,MTLTextureUsage usage)
{
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    desc.usage=usage;
    desc.storageMode=MTLStorageModeShared;
    auto result=[d newTextureWithDescriptor:desc];
    CHECK(result);
    return result;
}

auto pass()
{
    auto p=[MTLRenderPassDescriptor renderPassDescriptor];
    p.tileWidth=p.tileHeight=16;
    p.colorAttachments[0].loadAction=MTLLoadActionLoad;
    p.colorAttachments[0].storeAction=MTLStoreActionStore;
    return p;
}
auto pipeline(xMetalLibrary *lib,unsigned scale,MTLPixelFormat format)
{
    auto fn=[lib newFunctionWithName:scale==1?@"gatherPixels":@"averageQuad"];
    CHECK(fn);
    auto desc=[MTLTileRenderPipelineDescriptor new];
    desc.colorAttachments[0].pixelFormat=format;
    if (scale==2) desc.label=@"average";
    NSError *error=nil;
    auto state=[lib.device newRenderPipelineStateWithTileDescriptor:desc tileFunction:fn error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(state && !error && state.device==lib.device && !state.threadgroupSizeMatchesTileSize);
    CHECK(state.maxTotalThreadsPerThreadgroup==64 &&
          (scale==2 ? [state.label isEqualToString:@"average"] : !state.label));
    return state;
}

void encode(xMetalCommandBuffer *cmd,xMetalTilePipelineState *state,xMetalTexture *input,xMetalTexture *out,
            unsigned scale,unsigned x,unsigned y,uint16_t gain,unsigned bad=0)
{
    auto p=pass();
    if (bad==1) p.tileWidth=32;
    if (bad==2) p.colorAttachments[1].loadAction=MTLLoadActionLoad;
    if (bad==3) p.colorAttachments[0].storeAction=MTLStoreActionDontCare;
    if (bad==4) p.colorAttachments[0].loadAction=MTLLoadActionClear;
    if (bad==5) p.imageblockSampleLength=8;
    if (bad==6) p.renderTargetHeight=input.height-1;
    if (bad==7) p.sampleBufferAttachments[0].endOfFragmentSampleIndex=0;
    auto r=[cmd tileRenderCommandEncoderWithDescriptor:p colorTexture:input];
    if (!r) { CHECK(bad); return; }
    CHECK(r.tileWidth==16 && r.tileHeight==16 && r.device==cmd.device);
    p.tileWidth=32;
    if (bad!=8) [r setRenderPipelineState:state];
    [r setTileTexture:out atIndex:bad==9?32:scale==1?2:3];
    uint16_t origin[]={uint16_t(x),uint16_t(y)};
    if (bad!=10) [r setTileBytes:origin length:bad==11?2:4 atIndex:scale==1?4:1];
    if (bad!=12) [r setTileBytes:&gain length:bad==13?1:2 atIndex:scale==1?1:5];
    origin[0]=origin[1]=gain=65535; // callers need not keep inline bytes live
    if (bad!=14) [r dispatchThreadsPerTile:MTLSizeMake(bad==15?16:8,bad==16?4:8,bad==17?2:1)];
    if (bad==18) [r dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
    [r endEncoding];
}

void finish(xMetalCommandBuffer *cmd,Capture &wire,bool submitted,bool success)
{
    const auto before=wire.host.events.submissions;
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==(success?MTLCommandBufferStatusCompleted:MTLCommandBufferStatusError));
    CHECK(bool(cmd.error)!=success && wire.host.events.submissions==before+unsigned(submitted));
    CHECK(cmd.submittedFence==(submitted?before+1:0));
}

void rejected(xMetalLibrary *lib,Capture &wire,xMetalLibrary *other)
{
    auto q=[lib.device newCommandQueue];
    auto src=texture(lib.device,bgra,48,32,readColor|writeColor);
    auto dst=texture(lib.device,bgra,48,32,writeColor);
    auto p=pipeline(lib,1,bgra);
    auto mismatch=pipeline(lib,1,rgba), foreign=pipeline(other,1,bgra);
    auto fn=[lib newFunctionWithName:@"gatherPixels"];
    NSError *error=nil;
    CHECK(![lib.device newComputePipelineStateWithFunction:fn error:&error] && error);
    for (unsigned i=0;i<6;++i) {
        auto desc=[MTLTileRenderPipelineDescriptor new];
        desc.colorAttachments[0].pixelFormat=bgra;
        if (!i) desc.rasterSampleCount=2;
        if (i==1) desc.threadgroupSizeMatchesTileSize=YES;
        if (i==2) desc.colorAttachments[1].pixelFormat=bgra;
        if (i==3) desc.maxTotalThreadsPerThreadgroup=256;
        if (i==4) desc.tileBuffers[2].mutability=MTLMutabilityMutable;
        auto dev=i==5?other.device:lib.device;
        error=nil;
        CHECK(![dev newRenderPipelineStateWithTileDescriptor:desc tileFunction:fn error:&error] && error);
    }
    for (unsigned i=1;i<=34;++i) @autoreleasepool {
        auto cmd=[q commandBuffer];
        auto in=src, out=dst;
        if (i==19) in=texture(lib.device,bgra,47,32,readColor);
        if (i==20) in=texture(lib.device,bgra,48,31,readColor);
        if (i==21) in=texture(lib.device,bgra,48,32,MTLTextureUsageRenderTarget);
        if (i==22) in=texture(lib.device,bgra,48,32,MTLTextureUsageShaderRead);
        if (i==23) in=texture(other.device,bgra,48,32,readColor);
        if (i==24) out=src;
        if (i==25) out=texture(other.device,bgra,48,32,writeColor);
        if (i==26) out=texture(lib.device,rgba,48,32,writeColor);
        if (i==27) out=texture(lib.device,bgra,48,32,readColor);
        if (i==28) out=texture(lib.device,bgra,48,31,writeColor);
        encode(cmd,i==29?mismatch:i==30?foreign:p,in,out,1,i==31,i==32,i==33?0x7c00:i==34?0x2bff:0x3c00,i);
        finish(cmd,wire,false,false);
    }
}

void successful(xMetalLibrary *lib,Capture &wire)
{
    auto q=[lib.device newCommandQueue];
    for (auto scale:{1u,2u}) for (auto format:{rgba,bgra}) @autoreleasepool {
        auto state=pipeline(lib,scale,format);
        wire.scale=scale;
        wire.w=48; wire.h=32;
        wire.dw=48/scale+7; wire.dh=32/scale+9;
        auto input=texture(lib.device,format,wire.w,wire.h,readColor);
        auto output=texture(lib.device,format,wire.dw,wire.dh,writeColor);
        wire.source=input.backing->gpuAddress();
        wire.destination=output.backing->gpuAddress();
        uint64_t resident=0;
        for (unsigned i=0;i<6;++i) @autoreleasepool {
            auto cmd=i%2?[q commandBufferWithUnretainedReferences]:[q commandBuffer];
            const auto before=wire.host.events.allocations;
            const air::TileArguments values[]={{},{3,6,0x3800},{7,9,0x2c00},
                                               {2,1,0x7bff},{0,5,0},{4,7,0x3942}};
            auto args=values[i];
            wire.expected=args;
            encode(cmd,state,input,output,scale,args.x,args.y,args.gain);
            CHECK(wire.host.events.allocations==before);
            finish(cmd,wire,true,true);
            // Descriptor and IB only. One program per pipeline regardless of arguments.
            CHECK(wire.host.events.allocations==before+2);
            if (!i) resident=wire.program;
            CHECK(wire.program && wire.program==resident);
        }
    }
    // Queued commands use the same executable with distinct values.
    // All consumer-facing references remain caller-owned.
    auto state=pipeline(lib,2,bgra);
    auto src=texture(lib.device,bgra,wire.w,wire.h,readColor);
    auto dst=texture(lib.device,bgra,wire.dw,wire.dh,writeColor);
    wire.source=src.backing->gpuAddress();
    wire.destination=dst.backing->gpuAddress();
    auto first=[q commandBufferWithUnretainedReferences];
    auto second=[q commandBufferWithUnretainedReferences];
    encode(first,state,src,dst,2,1,2,0x3800);
    encode(second,state,src,dst,2,2,1,0x3800);
    wire.expected={1,2,0x3800};
    finish(first,wire,true,true);
    const auto one=wire.program;
    wire.expected={2,1,0x3800};
    finish(second,wire,true,true);
    CHECK(wire.program==one);
    for (unsigned i=0;i<12;++i) @autoreleasepool {
        auto cmd=i?[q commandBufferWithUnretainedReferences]:[q commandBuffer];
        auto origin=[lib.device newBufferWithLength:i==3?7:16 options:0];
        auto gain=i?[lib.device newBufferWithLength:16 options:0]:origin;
        auto fence=[lib.device newFence];
        if (i==10 || i==11) {
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:origin sourceOffset:0 toBuffer:gain destinationOffset:8 size:4];
            if (i==11) [blit updateFence:fence];
            [blit endEncoding];
        }
        @autoreleasepool {
            auto r=[cmd tileRenderCommandEncoderWithDescriptor:pass() colorTexture:src];
            if (i==11) [r waitForFence:fence beforeStages:MTLRenderStageTile];
            [r setRenderPipelineState:state];
            [r setTileTexture:dst atIndex:3];
            const id<MTLBuffer> __unsafe_unretained bindings[]={(id<MTLBuffer>)origin};
            const NSUInteger offsets[]={0};
            [r setTileBuffers:bindings offsets:offsets withRange:NSMakeRange(i==6?NSUIntegerMax:1,1)];
            [r setTileBufferOffset:i==4?2:4 atIndex:1];
            [r setTileBuffer:gain offset:i==5?16:8 atIndex:5];
            if (i==2) {
                const uint16_t value=0x3800;
                [r setTileBytes:&value length:2 atIndex:5];
            }
            [r dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
            if (i==1) [r updateFence:fence afterStages:MTLRenderStageTile];
            [r endEncoding];
        }
        wire.expected={3,2,0x3800};
        if (i!=3) {
            auto *coords=static_cast<uint16_t *>(origin.contents);
            coords[2]=i==7?8:3;
            coords[3]=2;
        }
        static_cast<uint16_t *>(gain.contents)[4]=(i==8 || i==2)?0x7c00:0x3800;
        if (i==9) gain=nil;
        finish(cmd,wire,i<3,i<3);
        CHECK(origin && (i==9 || gain) && fence);
    }
    for (unsigned i=0;i<3;++i) {
        auto cmd=[q commandBufferWithUnretainedReferences];
        __weak id gone=nil;
        __attribute__((objc_precise_lifetime)) NSArray *kept=nil;
        @autoreleasepool {
            auto p=pipeline(lib,2,bgra);
            auto input=texture(lib.device,bgra,wire.w,wire.h,readColor);
            auto output=texture(lib.device,bgra,wire.dw,wire.dh,writeColor);
            encode(cmd,p,input,output,2,1,2,0x3800);
            NSMutableArray *all=[NSMutableArray arrayWithObjects:p,input,output,nil];
            gone=all[i];
            [all removeObjectAtIndex:i];
            kept=all;
        }
        CHECK(!gone && kept.count==2);
        finish(cmd,wire,false,false);
    }
    wire.expected={};
    wire.timeout=true;
    auto cmd=[q commandBufferWithUnretainedReferences];
    encode(cmd,state,src,dst,2,0,0,0x3c00);
    finish(cmd,wire,true,false);
    CHECK(state && src && dst);
}
}

namespace {
void verifyViewStates()
{
    Allocation allocation{};
    allocation.mapping={1,0x8000,4096};
    allocation.external=true;
    const auto disjoint=[&]{return allocation.disjoint(0x20000,16);};
    CHECK(!disjoint()); // null address is ambiguous by default
    allocation.residentProgram=true;
    CHECK(disjoint());
    CHECK(!allocation.disjoint(0,1) && !allocation.disjoint(1,0) &&
          !allocation.disjoint(UINTPTR_MAX-2,3));
    allocation.token=1;
    CHECK(!disjoint());
    allocation.token=0;
    allocation.address=reinterpret_cast<void *>(0x5000);
    CHECK(!disjoint());
    allocation.address=nullptr;
    allocation.external=false;
    CHECK(!disjoint());
    allocation.external=true;
    allocation.clientLength=4;
    CHECK(!disjoint());
    allocation.clientLength=0;
    allocation.mapping.gpuAddr=0;
    CHECK(!disjoint());
    allocation.mapping.gpuAddr=UINT64_MAX-4095;
    CHECK(!disjoint());
    allocation.mapping.gpuAddr=0x8000;
    allocation.mapping.handle=0;
    CHECK(!disjoint());
    allocation.mapping.handle=1;
    allocation.mapping.bytes=0;
    CHECK(!disjoint());
    allocation.mapping.bytes=4096;
    struct Hold final : SurfaceHold {
        Hold() : SurfaceHold(0x4000) {}
        bool valid() const noexcept override {return true;}
        void isolate() noexcept override {}
    };
    allocation.surface=std::make_unique<Hold>();
    CHECK(!disjoint());
    allocation.residentProgram=false;
    CHECK(disjoint() && !allocation.disjoint(0x4fff,1));
    allocation.surface.reset();
    allocation.address=reinterpret_cast<void *>(0x4000);
    CHECK(disjoint() && !allocation.disjoint(0x3fff,2));
}

void rejectPartialUnmap(NSData *data)
{
    for (bool tokenFailure:{false,true}) {
        Events events{};
        @autoreleasepool {
            Capture *wire;
            auto dev=device(events,wire);
            wire->host.failUnmap=!tokenFailure;
            wire->failCpuUnmap=tokenFailure;
            auto fn=[library(dev,data) newFunctionWithName:@"gatherPixels"];
            auto pipeline=[MTLTileRenderPipelineDescriptor new];
            pipeline.colorAttachments[0].pixelFormat=bgra;
            NSError *error=nil;
            CHECK(fn && ![dev newRenderPipelineStateWithTileDescriptor:pipeline tileFunction:fn error:&error]);
            CHECK(error && events.maps==1 && events.unmaps==unsigned(tokenFailure) &&
                  !events.frees && !events.submissions);
            wire->host.failUnmap=wire->failCpuUnmap=false;
            std::unique_ptr<Buffer> buffer;
            CHECK(dev.session->newBuffer(4,buffer)==kIOReturnIOError && !buffer);
            uint32_t source=17, snapshot=39;
            CHECK(!copyInlineBytes(*dev.session,&snapshot,&source,4) && snapshot==39);
            IOSurfaceRef local=makeImage(64,64,256,16384,0,0x42475241,false,false);
            CHECK(local);
            const auto count=IOSurfaceGetUseCount(local);
            wire->surface=local;
            CHECK(![dev newTextureWithDescriptor:targetDescriptor(64,64) iosurface:local plane:0]);
            CHECK(!wire->imports && IOSurfaceGetUseCount(local)==count);
            wire->surface=nullptr;
            CFRelease(local);
        }
        CHECK(events.closes==1 && events.abandoned==1 && events.unmaps==1 && !events.frees);
    }
}

void excludeImported(NSData *data,bool wc,Events &events)
{
    Capture *wire;
    auto dev=device(events,wire,wc);
    IOSurfaceRef local=makeImage(64,64,256,16384,0,0x42475241,false,wc);
    CHECK(local);
    const auto count=IOSurfaceGetUseCount(local);
    wire->surface=local;
    Events siblingEvents{};
    @autoreleasepool {
        // Loading the shader unmaps its CPU view. A resident GPU-only BO
        // must not deny independent imports or CPU transfers on this session.
        auto resident=pipeline(library(dev,data),1,bgra);
        auto desc=targetDescriptor(64,64);
        if (wc) desc.cpuCacheMode=MTLCPUCacheModeWriteCombined;
        auto imported=[dev newTextureWithDescriptor:desc iosurface:local plane:0];
        CHECK(imported && imported.iosurface==local && !imported.backing->contents() && wire->imports==1);
        auto own=texture(dev,bgra,64,64,readColor|writeColor);
        auto q=[dev newCommandQueue];
        uint32_t sent=0xa1b2c3d4, received=0;
        const auto region=MTLRegionMake2D(7,13,1,1);
        [own replaceRegion:region mipmapLevel:0 withBytes:&sent bytesPerRow:4];
        [own getBytes:&received bytesPerRow:4 fromRegion:region mipmapLevel:0];
        CHECK(sent==received);
        Capture *siblingWire;
        auto sibling=device(siblingEvents,siblingWire);
        auto address=static_cast<uint8_t *>(IOSurfaceGetBaseAddress(local));
        CHECK(address);
        for (auto current:{dev.session,sibling.session}) {
            uint32_t sink=0x12345678;
            for (unsigned offset:{0u,2u,16380u,16382u})
                CHECK(!copyInlineBytes(*current,&sink,address+offset,4));
            CHECK(!copyInlineBytes(*current,address,&sink,4));
            CHECK(sink==0x12345678);
        }
        auto constants=[dev newBufferWithLength:5 options:MTLResourceStorageModeShared];
        auto input=static_cast<uint8_t *>(constants.contents);
        uint32_t marker=0x87654321, copied=0;
        CHECK(input);
        std::memcpy(input+1,&marker,4);
        CHECK(copyInlineBytes(*dev.session,&copied,input+1,4) && copied==marker);
        CHECK(!copyInlineBytes(*dev.session,&copied,input+2,4));
        CHECK(!copyInlineBytes(*dev.session,input,&copied,4));
        CHECK(!copyInlineBytes(*dev.session,&copied,&copied,4));
        CHECK(!copyInlineBytes(*dev.session,&copied,reinterpret_cast<void *>(UINTPTR_MAX-2),4));
        CHECK(!copyInlineBytes(*dev.session,&copied,nullptr,4));
        CHECK(!copyInlineBytes(*dev.session,&copied,&marker,0));
        uint8_t src[4097]={1}, sink[4097]={};
        CHECK(!copyInlineBytes(*dev.session,sink,src,sizeof(src)) && !sink[0]);
        CHECK(copyInlineBytes(*dev.session,sink,src,4096) && sink[0]==1);
        auto blocked=[q commandBuffer];
        auto rule=[blocked tileRenderCommandEncoderWithDescriptor:pass() colorTexture:own];
        auto later=texture(dev,bgra,64,64,writeColor);
        uint16_t gain=0x3c00;
        CHECK(rule && later);
        [rule setRenderPipelineState:resident];
        [rule setTileTexture:later atIndex:2];
        [rule setTileBytes:address length:4 atIndex:4];
        [rule setTileBytes:&gain length:2 atIndex:1];
        [rule dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
        [rule endEncoding];
        finish(blocked,*wire,false,false);
        auto rejected=[q commandBuffer];
        CHECK(![rejected tileRenderCommandEncoderWithDescriptor:pass() colorTexture:imported]);
        finish(rejected,*wire,false,false);
        auto out=[q commandBuffer];
        auto encoder=[out tileRenderCommandEncoderWithDescriptor:pass() colorTexture:own];
        CHECK(encoder);
        [encoder setTileTexture:imported atIndex:2];
        [encoder endEncoding];
        finish(out,*wire,false,false);

        // Even the low-level API rejects a surface in either position,
        // independently of the descriptor or caller's usage declarations.
        std::string error;
        auto lib=air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        auto shader=lib->compileTile(XMETAL_A840_CHIP_ID,"gatherPixels",air::TextureFormat::BGRA8Unorm,{},error);
        CHECK(shader);
        const auto before=events.allocations;
        for (auto reverse:{false,true}) {
            const auto fmt=air::TextureFormat::BGRA8Unorm;
            const NativeCompute::TextureView views[]={
                {reverse?own.backing:imported.backing,fmt,0,1,64,64,256},
                {reverse?imported.backing:own.backing,fmt,1,2,64,64,256}};
            Completion result{};
            CHECK(NativeCompute::executeTextures(*dev.session,*shader,views,2,8,8,1000000000ULL,
                                                 result,{},16,16)==kIOReturnNotPermitted);
            CHECK(!result.fence && !events.submissions && events.allocations==before);
        }
    }
    CHECK(IOSurfaceGetUseCount(local)==count && wire->released==1);
    wire->surface=nullptr;
    CFRelease(local);
}
}

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    Events events{},other{},different{},coherent{},wc{};
    @autoreleasepool {
        auto bytes=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(bytes.length);
        verifyViewStates();
        rejectPartialUnmap(bytes);
        excludeImported(bytes,false,coherent);
        excludeImported(bytes,true,wc);
        Capture *capture,*peer,*mismatch;
        auto lib=library(device(events,capture),bytes);
        auto foreign=library(device(other,peer),bytes);
        auto wrong=library(device(different,mismatch,false,true),bytes);
        auto d=[MTLTileRenderPipelineDescriptor new];
        d.colorAttachments[0].pixelFormat=bgra;
        NSError *error=nil;
        CHECK(![wrong.device newRenderPipelineStateWithTileDescriptor:d
                                                         tileFunction:[wrong newFunctionWithName:@"averageQuad"]
                                                                error:&error]);
        CHECK(error && !different.allocations);
        rejected(lib,*capture,foreign);
        successful(lib,*capture);
        CHECK(events.submissions==30 && events.waits==30);
        std::puts("PASS tile render recording, 29 native IBs, 42 bad passes, 4 weak expirations, "
                  "buffer-backed constants and writer hazards, "
                  "one executable per pipeline with immutable UBO snapshots, partial unmaps, inline bytes and imported surface isolation");
    }
}
