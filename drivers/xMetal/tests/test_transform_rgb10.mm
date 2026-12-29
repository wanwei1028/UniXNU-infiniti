// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../xMetalIOSurface.h"
#import "../System/LibraryFiles.h"
#import <CoreVideo/CoreVideo.h>
#include "TimelineChannel.hpp"
#include "../NativeImage.hpp"
#include "../System/Video420.hpp"
#include "xMetalAir.hpp"
@interface xMetalRenderPipelineState (TransformTest)
- (const xmetal::air::Shader *)fragment;
@end
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (TransformTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr size_t w=82,h=70;
constexpr auto format=MTLPixelFormat(543);
uint32_t pixel(unsigned x,unsigned y)
{
    return ((x*21+y*37)&1023) | (((x*3+y*17)&1023)<<10) | (((x*x+9*y)&1023)<<20);
}
unsigned block(unsigned x,unsigned y,unsigned shift)
{
    unsigned sum=0;
    for (unsigned i=0;i<4;++i) sum+=(pixel(x*2+i%2,y*2+i/2)>>shift)&1023;
    return (sum+2)/4;
}
uint32_t reconstructed(int x,int y)
{
    auto channel=[&](unsigned shift) {
        unsigned sum=0;
        for (int j=0;j<4;++j) for (int i=0;i<4;++i) {
            const auto u=std::clamp((2*x+1+i-2)/4,0,int(w/2)-1);
            const auto v=std::clamp((2*y+1+j-2)/4,0,int(h/2)-1);
            sum+=block(u,v,shift);
        }
        return (sum+8)/16;
    };
    return 0xc0000000u | (channel(20)<<20) | (pixel(x,y)&0xffc00) | channel(0);
}
void partialStore()
{
    uint16_t g[h][88],br[h/2][92];
    uint32_t pixels[h][96];
    std::memset(g,0xcd,sizeof(g));
    std::memset(br,0xcd,sizeof(br));
    std::memset(pixels,0xcd,sizeof(pixels));
    for (unsigned y=0;y<h;++y) for (unsigned x=0;x<w;++x) {
        g[y][x]=((pixel(x,y)>>10)&1023)*64;
        if (y<h/2) br[y][x]=block(x/2,y,x&1 ? 0:20)*64;
    }
    auto *green=reinterpret_cast<uint8_t *>(g),*pair=reinterpret_cast<uint8_t *>(br);
    auto *packed=reinterpret_cast<uint8_t *>(pixels);
    video420::loadRGB10(green,sizeof(g[0]),pair,sizeof(br[0]),w,h,packed,sizeof(pixels[0]));
    for (unsigned y=0;y<h;++y) for (unsigned x=0;x<96;++x)
        CHECK(pixels[y][x]==(x<w ? reconstructed(x,y):0xcdcdcdcdu));
    for (unsigned pass=0;pass<2;++pass) {
        if (pass) {
            pixels[32][63]&=0x3fffffffu; // Same RGB, but the tile was written.
            pixels[h-1][w-1]^=0x3fffffffu;
        }
        video420::storeRGB10(green,sizeof(g[0]),pair,sizeof(br[0]),w,h,packed,sizeof(pixels[0]),true);
        for (unsigned y=0;y<h;++y) for (unsigned x=0;x<88;++x)
            CHECK(g[y][x]==(x<w ? ((pixels[y][x]>>10)&1023)*64:0xcdcd));
        for (unsigned y=0;y<h/2;++y) for (unsigned x=0;x<92;++x) {
            if (x>=w) { CHECK(br[y][x]==0xcdcd); continue; }
            const unsigned shift=x&1 ? 0:20;
            unsigned expected=block(x/2,y,shift);
            if (pass && x/32==y/16 && x>=32) {
                unsigned sum=0;
                for (unsigned i=0;i<4;++i) sum+=(pixels[2*y+i/2][(x&~1u)+i%2]>>shift)&1023;
                expected=(sum+2)/4;
            }
            CHECK(br[y][x]==expected*64);
        }
    }
}
void inspect(HostChannel &host,uint64_t address,size_t words,uint64_t gpu,size_t pitch,
             unsigned &draws,bool &target,bool &transfer,unsigned depth=0)
{
    CHECK(depth<3 && words && words<=0xfffff);
    auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,4*words,1));
    for (size_t i=0;i<words;) {
        const auto hdr=p[i++],type=hdr>>28,n=hdr&(type==4 ? 127u : 16383u),op=(hdr>>16)&127;
        CHECK((type==4 || type==7) && i+n<=words);
        if (type==4 && ((hdr>>8)&0x3ffff)==0x8822) {
            CHECK(n>=5 && (p[i]&255)==55 && p[i+1]==pitch/64);
            CHECK((p[i+3]|(uint64_t(p[i+4])<<32))==gpu);
            target=true;
        }
        if (type==4 && ((hdr>>8)&0x3ffff)==0x88d7 && n==4) {
            CHECK(p[i]==0x1b80 && (p[i+1]|(uint64_t(p[i+2])<<32))==gpu && p[i+3]==pitch/64);
            transfer=true;
        }
        if (type==7 && op==0x3f) {
            CHECK(n==3);
            inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],gpu,pitch,draws,target,transfer,depth+1);
        } else if (type==7 && op==0x38) ++draws;
        i+=n;
    }
}
void exercise(xMetalDevice *device,xMetalRenderPipelineState *pipeline,TimelineChannel *wire,
              IOSurfaceRef s,unsigned frame)
{
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    CHECK(![device newTextureWithDescriptor:td iosurface:s plane:1]);
    CHECK(![device newTextureWithDescriptor:td iosurface:s plane:0 slice:1]);
    CHECK(![device newTextureWithDescriptor:td]);
    td.usage=MTLTextureUsageShaderWrite;
    CHECK(![device newTextureWithDescriptor:td iosurface:s plane:0]);
    td.usage=MTLTextureUsageRenderTarget | (frame ? MTLTextureUsageShaderRead : MTLTextureUsageUnknown);
    auto t=[device newTextureWithDescriptor:td iosurface:s plane:0];
    CHECK(t && t.iosurface==s && t.pixelFormat==format && t.bytesPerRow==384);
    CHECK(![t newTextureViewWithPixelFormat:MTLPixelFormatRGB10A2Unorm]);
    xmetal::a8xx::ImageSpec image{};
    xmetal::a8xx::ImageLayout layout{};
    CHECK(attachmentSurface(t,image,layout) && image.format==xmetal::a8xx::Format::RGB10A2Unorm);
    const auto gpu=t.backing->gpuAddress();
    const auto pitch=t.bytesPerRow;
    auto row=[&](unsigned p,unsigned y) {
        return reinterpret_cast<uint16_t *>(static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(s,p))+
                                           IOSurfaceGetBytesPerRowOfPlane(s,p)*y);
    };
    CHECK(!IOSurfaceLock(s,0,nullptr));
    for (unsigned p=0;p<2;++p) for (unsigned y=0;y<(h>>p);++y) {
        std::memset(row(p,y),0xcd,IOSurfaceGetBytesPerRowOfPlane(s,p));
        for (unsigned x=0;x<w;++x) row(p,y)[x]=(p ? (x&1 ? 71:823) : 367)<<6;
    }
    CHECK(!IOSurfaceUnlock(s,0,nullptr));
    auto src=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    src.usage=MTLTextureUsageShaderRead;
    src.storageMode=MTLStorageModeShared;
    xMetalTexture *input=nil;
    if (frame==5) {
        CVPixelBufferRef cv=nullptr;
        auto props=@{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
        CHECK(!CVPixelBufferCreate(nullptr,w,h,'xf20',(__bridge CFDictionaryRef)props,&cv));
        auto source=CVPixelBufferGetIOSurface(cv);
        CHECK(source && !IOSurfaceLock(source,0,nullptr));
        for (unsigned p=0;p<2;++p) for (unsigned y=0;y<(h>>p);++y) {
            auto *line=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(source,p))+
                       y*IOSurfaceGetBytesPerRowOfPlane(source,p);
            for (unsigned x=0;x<w;++x) reinterpret_cast<uint16_t *>(line)[x]=
                (p ? block(x/2,y,x&1 ? 0:20) : (pixel(x,y)>>10)&1023)*64;
        }
        CHECK(!IOSurfaceUnlock(source,0,nullptr));
        src.pixelFormat=format;
        input=[device newTextureWithDescriptor:src iosurface:source plane:0];
        CFRelease(cv);
    } else input=[device newTextureWithDescriptor:src];
    CHECK(input);
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=t;
    pass.loadAction=frame ? MTLLoadActionLoad : MTLLoadActionClear;
    pass.storeAction=MTLStoreActionStore;
    pass.executionMode=xMetalRenderModeGmem;
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    const unsigned passes=frame==3 ? 2:1;
    for (unsigned i=0;i<passes;++i) {
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        [enc setRenderPipelineState:pipeline];
        float pos[]={-1,-1,3,-1,-1,3},matrices[36]{},dx=0;
        for (unsigned j=0;j<3;++j) matrices[j*12]=matrices[j*12+5]=matrices[j*12+10]=1;
        uint8_t config[400]{};
        [enc setVertexBytes:pos length:sizeof(pos) atIndex:0];
        [enc setVertexBytes:matrices length:sizeof(matrices) atIndex:1];
        [enc setVertexBytes:&dx length:sizeof(dx) atIndex:2];
        [enc setVertexBytes:config length:sizeof(config) atIndex:3];
        [enc setFragmentBytes:config length:sizeof(config) atIndex:0];
        [enc setFragmentTexture:input atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
    xMetalBuffer *copy=nil;
    if (frame==4) {
        const uint32_t value=0xcafedead;
        auto source=[device newBufferWithBytes:&value length:4 options:MTLResourceStorageModeShared];
        copy=[device newBufferWithLength:4 options:MTLResourceStorageModeShared];
        auto blit=[cmd blitCommandEncoder];
        CHECK(source && copy && blit);
        [blit copyFromBuffer:source sourceOffset:0 toBuffer:copy destinationOffset:0 size:4];
        [blit endEncoding];
    }
    const auto before=wire->snapshot();
    unsigned completed=0;
    const auto seed=IOSurfaceGetSeed(s);
    unsigned draws=0;
    bool target=false,transfer=false;
    wire->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto prior=draws;
        inspect(host,ib.iova,ib.bytes/4,gpu,pitch,draws,target,transfer);
        if (draws==prior) return;
        if (frame==5) {
            auto *samples=host.translate(input.backing->gpuAddress(),input.bytesPerRow*h,1);
            for (unsigned y=0;y<h;++y) for (unsigned x=0;x<w;++x)
                CHECK(reinterpret_cast<const uint32_t *>(samples+y*input.bytesPerRow)[x]==reconstructed(x,y));
        }
        auto *bo=host.translate(gpu,pitch*h,3);
        // TimelineChannel models retirement only. Supply the shader output explicitly.
        for (unsigned y=0;y<h;++y) {
            auto *dst=reinterpret_cast<uint32_t *>(bo+y*pitch);
            for (unsigned x=0;x<w;++x) {
                if (completed) CHECK(dst[x]==reconstructed(x,y));
                else if (frame) CHECK(dst[x]==(0xc0000000u|(823u<<20)|(367u<<10)|71u));
                dst[x]=pixel(x,y);
            }
        }
    };
    [cmd commit];
    wire->await(before.submissions+1,before.waits+1);
    CHECK(IOSurfaceGetSeed(s)==seed && IOSurfaceIsInUse(s));
    if (frame==2) {
        CHECK(!IOSurfaceLock(s,0,nullptr));
        row(0,0)[0]=0xa000;
        CHECK(!IOSurfaceUnlock(s,0,nullptr));
    }
    wire->allow(1);
    if (passes==2) {
        wire->await(before.submissions+2,before.waits+2);
        CHECK(draws && IOSurfaceGetSeed(s)==seed+1);
        completed=1;
        draws=0;
        wire->allow(1);
    }
    if (copy) {
        wire->await(before.submissions+2,before.waits+2);
        CHECK(IOSurfaceGetSeed(s)==seed+1);
        wire->inspect=nullptr;
        wire->allow(1);
    }
    [cmd waitUntilCompleted];
    wire->inspect=nullptr;
    if (copy) CHECK(*static_cast<uint32_t *>(copy.contents)==0xcafedead);
    CHECK(draws && target && transfer);
    if (frame==2) {
        CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error && IOSurfaceGetSeed(s)==seed+1);
        CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
        CHECK(row(0,0)[0]==0xa000 && row(1,0)[0]==823*64);
        CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
        return;
    }
    if (cmd.error) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && draws && IOSurfaceGetSeed(s)==seed+passes);
    CHECK(!IOSurfaceLock(s,kIOSurfaceLockReadOnly,nullptr));
    for (unsigned p=0;p<2;++p) for (unsigned y=0;y<(h>>p);++y) {
        for (unsigned x=0;x<w;++x) {
            unsigned code=(pixel(x,y)>>10)&1023;
            if (p) code=block(x/2,y,x&1 ? 0:20);
            CHECK(row(p,y)[x]==code*64);
        }
        for (size_t x=w;x<IOSurfaceGetBytesPerRowOfPlane(s,p)/2;++x) CHECK(row(p,y)[x]==0xcdcd);
    }
    CHECK(!IOSurfaceUnlock(s,kIOSurfaceLockReadOnly,nullptr));
}
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==2);
        partialStore();
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        wire->host.device.va_size=64u<<20;
        wire->host.params.max_bo_bytes=16u<<20;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *error=nil;
        auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
        CHECK(lib && !error);
        auto d=[xMetalRenderPipelineDescriptor new];
        d.vertexFunction=[lib newFunctionWithName:@"vertexTransform_1_Pixel"];
        d.fragmentFunction=[lib newFunctionWithName:@"fragmentTransformRGBA"];
        d.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
        d.vertexDescriptor.attributes[0].format=MTLVertexFormatFloat2;
        d.vertexDescriptor.layouts[0].stride=8;
        d.colorPixelFormat=format;
        auto pipeline=[device newRenderPipelineStateWithDescriptor:d error:&error];
        CHECK(pipeline && !error);
        d.colorPixelFormat=MTLPixelFormatRGB10A2Unorm;
        auto ordinary=[device newRenderPipelineStateWithDescriptor:d error:&error];
        CHECK(ordinary && !error && ordinary.fragment!=pipeline.fragment);
        const auto &a=ordinary.fragment->binary(),&b=pipeline.fragment->binary();
        CHECK(a.code_bytes && b.code_bytes && (a.code_bytes!=b.code_bytes || std::memcmp(a.code,b.code,a.code_bytes)));
        auto sdk=[MTLRenderPipelineDescriptor new];
        sdk.vertexDescriptor=d.vertexDescriptor;
        sdk.colorAttachments[0].pixelFormat=format;
        auto again=[device newRenderPipelineStateWithDescriptor:sdk vertexFunction:d.vertexFunction
                                               fragmentFunction:d.fragmentFunction error:&error];
        CHECK(again && !error && again.fragment==pipeline.fragment);
        unsigned frame=0;
        for (unsigned fmt : {'x420','xf20','x420','xf20','x420','x420'}) {
            CVPixelBufferRef cv=nullptr;
            auto props=@{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
            CHECK(!CVPixelBufferCreate(nullptr,w,h,fmt,(__bridge CFDictionaryRef)props,&cv));
            auto s=CVPixelBufferGetIOSurface(cv);
            CHECK(s);
            const auto uses=IOSurfaceGetUseCount(s);
            @autoreleasepool { exercise(device,pipeline,wire,s,frame++); }
            CHECK(IOSurfaceGetUseCount(s)==uses);
            CFRelease(cv);
        }
        puts("PASS VideoStabilizationV2 PSO, A840 draw packets, simulated GPU output and 543 retirement");
    }
}
