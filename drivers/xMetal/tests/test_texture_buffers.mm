// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <array>
#include <vector>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%s:%d: %s\n",__FILE__,__LINE__,#x); std::abort(); } } while (0)
#else
#import "ComputeCapture.hpp"
#import "TimelineChannel.hpp"
#import "IB2Oracle.hpp"
#import "../xMetalRender.h"
#include "../NativeTextureFormat.hpp"
#endif

static void lineRead(dispatch_data_t bytes)
{
#if defined(XMETAL_APPLE_REFERENCE)
    auto d=MTLCreateSystemDefaultDevice();
#else
    auto channel=std::make_unique<TimelineChannel>();
    auto *trace=channel.get();
    trace->inspect=[](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        auto *data=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        const size_t words=ib.bytes/4;
        const size_t start=(words>=sm8850gpu::context::prefixWords &&
            !std::memcmp(data,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? sm8850gpu::context::prefixWords : 0u;
        bool found=false;
        CHECK(ib2_test::walk(data+start,words-start,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
            if (reg && op==0xa9e4) {
                CHECK(n==2);
                auto *t=reinterpret_cast<const uint32_t *>(host.translate(ib2_test::address(p),80,1));
                CHECK(t[2]==(3072|(1<<15)) && t[3]==0x158c18 && t[6]==6144*8);
                CHECK(t[17]==(1u<<31));
                found=true;
            }
            return true;
        }) && found);
    };
    trace->allow(2);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d=[[xMetalDevice alloc] initWithSession:session];
#endif
    NSError *error=nil;
    auto lib=[d newLibraryWithData:bytes error:&error];
    auto q=[d newCommandQueue];
    auto td=[MTLTextureDescriptor new];
    td.textureType=MTLTextureType1D;
    td.width=3072;
    td.pixelFormat=MTLPixelFormatR16Uint;
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> src=(id)[d newTextureWithDescriptor:td];
    CHECK(lib && !error && src && q && src.textureType==MTLTextureType1D && src.width==3072);
    uint16_t input[3072],output[3072]{};
    for (unsigned i=0;i<3072;++i) input[i]=uint16_t(257*(i&255));
    [src replaceRegion:MTLRegionMake1D(0,3072) mipmapLevel:0 withBytes:input bytesPerRow:0];
    [src getBytes:output bytesPerRow:0 fromRegion:MTLRegionMake1D(0,3072) mipmapLevel:0];
    CHECK(!memcmp(input,output,sizeof(input)));
#ifndef XMETAL_APPLE_REFERENCE
    td.height=2;
    CHECK(![d newTextureWithDescriptor:td]);
    td.height=1;
    td.usage=MTLTextureUsageShaderWrite;
    CHECK(![d newTextureWithDescriptor:td]);
#endif
    td.textureType=MTLTextureType2D;
    td.pixelFormat=MTLPixelFormatRGBA8Unorm;
    td.width=td.height=64;
    td.usage=MTLTextureUsageRenderTarget;
    auto dst=[d newTextureWithDescriptor:td];
    CHECK(dst);
    for (NSString *name in @[@"lineRead",@"lineRead32"]) {
        auto p=[MTLRenderPipelineDescriptor new];
        p.colorAttachments[0].pixelFormat=td.pixelFormat;
#ifdef XMETAL_APPLE_REFERENCE
        p.vertexFunction=[lib newFunctionWithName:@"lineVertex"];
        p.fragmentFunction=[lib newFunctionWithName:name];
        auto state=[d newRenderPipelineStateWithDescriptor:p error:&error];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=dst;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
#else
        auto state=[d newRenderPipelineStateWithDescriptor:p vertexFunction:[lib newFunctionWithName:@"lineVertex"]
                                         fragmentFunction:[lib newFunctionWithName:name] error:&error];
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=dst;
        pass.loadAction=MTLLoadActionLoad;
        pass.storeAction=MTLStoreActionStore;
#endif
        if (!state) NSLog(@"%@ %@",name,error);
        CHECK(state && !error);
        auto cmd=[q commandBuffer];
        auto e=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(e);
        [e setRenderPipelineState:state];
        [e setFragmentTexture:(id)src atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
#ifdef XMETAL_APPLE_REFERENCE
        uint32_t pixels[4096]{};
        [dst getBytes:pixels bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
        for (unsigned i=0;i<4096;++i)
            CHECK(pixels[i]==(0xff000000u|([name isEqual:@"lineRead"]?255-i%64:i%64)));
#endif
    }
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(trace->snapshot().submissions==2);
#endif
    std::puts("PASS R16Uint 3072x1 upload/readback, ushort and uint fragment reads");
}

static void packed565(dispatch_data_t bytes)
{
    static_assert(MTLPixelFormatB5G6R5Unorm==40);
    constexpr unsigned stride=263;
    constexpr uint16_t colors[]={0xf800,0x07e0,0x001f,0xffff,0,0x0a1d,0xb7ca,0x7bef};
    auto source=[](unsigned x,unsigned y) {return colors[(x+3*y)%8];};
#ifdef XMETAL_APPLE_REFERENCE
    auto d=MTLCreateSystemDefaultDevice();
#else
    auto channel=std::make_unique<TimelineChannel>();
    auto *trace=channel.get();
    unsigned seen=0;
    trace->inspect=[source,&seen](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        auto *data=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        const size_t words=ib.bytes/4;
        const size_t start=(words>=sm8850gpu::context::prefixWords &&
            !std::memcmp(data,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? sm8850gpu::context::prefixWords : 0u;
        bool found=false;
        CHECK(ib2_test::walk(data+start,words-start,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
            if (reg && op==0xa9e4) {
                CHECK(n==2);
                auto *t=reinterpret_cast<const uint32_t *>(host.translate(ib2_test::address(p),80,1));
                // Independent A8xx descriptor check. FMT6_5_6_5_UNORM, WXYZ, X/Y/Z/ONE.
                CHECK(t[2]==(256|(256<<15)) && t[6]==512*8);
                CHECK(t[3]==(0x0eu|(1u<<8)|(3u<<10)|(4u<<13)|(5u<<16)|(2u<<19)));
                if (!seen) CHECK(t[17] & (1u<<31));
                else CHECK((t[16]&0x3c)==0x14 && (t[17]&(1u<<29)) && !(t[17]&(1u<<31)));
                ++seen;
                auto *image=reinterpret_cast<const uint16_t *>(host.translate(t[0]|(uint64_t(t[1]&0x1ffff)<<32),512*256,3));
                for (unsigned y=0;y<256;++y)
                    for (unsigned x=0;x<256;++x) CHECK(image[y*256+x]==source(x,y));
                found=true;
            }
            return true;
        }) && found);
    };
    trace->allow(2);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d=[[xMetalDevice alloc] initWithSession:session];
#endif
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatB5G6R5Unorm
        width:256 height:256 mipmapped:NO];
    td.resourceOptions=0;
    td.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> src=(id)[d newTextureWithDescriptor:td];
    CHECK(src && src.textureType==MTLTextureType2D && src.width==256 && src.height==256 &&
          src.pixelFormat==MTLPixelFormatB5G6R5Unorm && src.storageMode==MTLStorageModeShared);
    std::vector<uint16_t> input(stride*256,0x6bad),output(input);
    for(unsigned y=0;y<256;++y)
        for(unsigned x=0;x<256;++x) input[y*stride+x]=source(x,y);
    const auto region=MTLRegionMake2D(0,0,256,256);
    [src replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:2*stride];
    [src getBytes:output.data() bytesPerRow:2*stride fromRegion:region mipmapLevel:0];
    CHECK(input==output);
    uint16_t sub[4]={0x1234,0x5678,0xabcd,0x3b3b};
    [src replaceRegion:MTLRegionMake2D(253,255,3,1) mipmapLevel:0 withBytes:sub bytesPerRow:8];
    [src getBytes:output.data() bytesPerRow:2*stride fromRegion:region mipmapLevel:0];
    for(unsigned i=0;i<3;++i) CHECK(output[255*stride+253+i]==sub[i]);
    [src replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:2*stride];
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(((xMetalTexture *)src).bytesPerRow==512 && storageFormat(td.pixelFormat)==xmetal::air::TextureFormat::Invalid);
    for (unsigned i=0;i<9;++i) {
        MTLTextureDescriptor *bad=[td copy];
        switch(i) {
            case 0:bad.usage=MTLTextureUsageUnknown;break;
            case 1:bad.usage=MTLTextureUsageRenderTarget;break;
            case 2:bad.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;break;
            case 3:bad.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;break;
            case 4:bad.mipmapLevelCount=2;break;
            case 5:bad.storageMode=MTLStorageModePrivate;break;
            case 6:bad.textureType=MTLTextureType2DArray;bad.arrayLength=2;break;
            case 7:bad.textureType=MTLTextureType2DMultisample;bad.sampleCount=4;break;
            case 8:bad.textureType=MTLTextureTypeCube;break;
        }
        CHECK(![d newTextureWithDescriptor:bad]);
    }
#endif
    auto target=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:64 height:64 mipmapped:NO];
    target.storageMode=MTLStorageModeShared;
    target.usage=MTLTextureUsageRenderTarget;
    auto dst=[d newTextureWithDescriptor:target];
    NSError *error=nil;
    auto lib=[d newLibraryWithData:bytes error:&error];
    auto q=[d newCommandQueue];
    CHECK(lib && !error && dst && q);
    for (NSString *name in @[@"read565",@"sample565"]) {
        auto p=[MTLRenderPipelineDescriptor new];
        p.colorAttachments[0].pixelFormat=target.pixelFormat;
#ifdef XMETAL_APPLE_REFERENCE
        p.vertexFunction=[lib newFunctionWithName:@"lineVertex"];
        p.fragmentFunction=[lib newFunctionWithName:name];
        auto state=[d newRenderPipelineStateWithDescriptor:p error:&error];
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=dst;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
#else
        auto state=[d newRenderPipelineStateWithDescriptor:p vertexFunction:[lib newFunctionWithName:@"lineVertex"]
                                         fragmentFunction:[lib newFunctionWithName:name] error:&error];
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=dst;
        pass.loadAction=MTLLoadActionLoad;
        pass.storeAction=MTLStoreActionStore;
#endif
        if (!state) NSLog(@"%@ %@",name,error);
        CHECK(state && !error);
        auto cmd=[q commandBuffer];
        auto e=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(e);
        [e setRenderPipelineState:state];
        [e setFragmentTexture:(id)src atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
#ifdef XMETAL_APPLE_REFERENCE
        uint8_t pixels[4096][4]{};
        [dst getBytes:pixels bytesPerRow:256 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
        const bool linear=[name isEqual:@"sample565"];
        for(unsigned i=0;i<4096;++i) {
            const auto a=source(i%64,0),b=source(i%64+linear,0);
            for (unsigned c=0;c<3;++c) {
                const unsigned shift=c==0?11:c==1?5:0, mask=c==1?63:31;
                const int expected=int(((((a>>shift)&mask)+((b>>shift)&mask))*255+mask)/(2*mask));
                CHECK(std::abs(expected-int(pixels[i][c]))<=1);
            }
            CHECK(pixels[i][3]==255);
        }
#endif
    }
#ifdef XMETAL_APPLE_REFERENCE
    std::puts("PASS Apple Metal B5G6R5 4096 exact texel positions and 4096 linear half-texel samples, opaque alpha");
#else
    CHECK(trace->snapshot().submissions==2 && seen==2);
    std::puts("PASS xMetal B5G6R5 padded copies, read and linear sample PM4, 9 rejected descriptors");
#endif
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==2);
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
#if defined(XMETAL_APPLE_REFERENCE)
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
#else
        static Events events;
        Capture *wire=nullptr;
        auto device=open(events,&wire);
        std::string reason;
        auto catalog=xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,reason);
        CHECK(catalog);
#endif
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        lineRead(bytes);
        packed565(bytes);
        NSError *error=nil;
        auto lib=[device newLibraryWithData:bytes error:&error];
        CHECK(lib && !error);
        auto fn=[lib newFunctionWithName:@"tint"];
        auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
        if (!pipeline) std::fprintf(stderr,"%s\n",error.localizedDescription.UTF8String);
        auto queue=[device newCommandQueue];
        CHECK(fn && pipeline && !error && queue);
        for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA32Float}) @autoreleasepool {
            const unsigned unit=format==MTLPixelFormatRGBA32Float?16:4;
            constexpr unsigned from=256,to=512;
            std::array<uint8_t,2048> raw{}, guards{};
            guards.fill(0x5c);
            for (unsigned i=0;i<64;++i) {
                auto *p=raw.data()+from+i*unit;
                if (unit==4) {
                    for (unsigned j=0;j<4;++j) p[j]=uint8_t(4*i+j);
                } else {
                    float v[]={i/64.f,-0.5f,2.f,0.25f};
                    std::memcpy(p,v,sizeof(v));
                }
            }
            auto src=[device newBufferWithBytes:raw.data() length:raw.size() options:0];
            auto dst=[device newBufferWithBytes:guards.data() length:guards.size() options:0];
            auto desc=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:format width:64
                            resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
            auto a=[src newTextureWithDescriptor:desc offset:from bytesPerRow:64*unit];
            desc.usage=MTLTextureUsageShaderWrite;
            if (format==MTLPixelFormatBGRA8Unorm) {
#ifndef XMETAL_APPLE_REFERENCE
                CHECK(![dst newTextureWithDescriptor:desc offset:to bytesPerRow:64*unit]);
#endif
                desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
            }
            auto b=[dst newTextureWithDescriptor:desc offset:to bytesPerRow:64*unit];
            CHECK(a && b && a.usage==MTLTextureUsageShaderRead && b.usage==MTLTextureUsageShaderWrite);
#if defined(XMETAL_APPLE_REFERENCE)
            constexpr unsigned cases=2;
#else
            constexpr unsigned cases=8;
            auto code=catalog->compileDirectBuffers(device.chipID,"tint",{},reason,storageFormat(format));
            CHECK(code && code->elementBytes()==unit && code->textureBufferFormat()==storageFormat(format));
            auto *p=reinterpret_cast<const uint8_t *>(code->binary().code);
            wire->binary.assign(p,p+code->binary().code_bytes);
            wire->starts[0]=wire->address(src.contents)+from;
            wire->starts[1]=wire->address(dst.contents)+to;
            wire->words=64*unit/4;
#endif
            for (unsigned i=0;i<cases;++i) @autoreleasepool {
                auto cmd=i==1?[queue commandBufferWithUnretainedReferences]:[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                CHECK(e);
                [e setComputePipelineState:pipeline];
                [e setTexture:i==3?b:a atIndex:0];
                if (i!=4) [e setTexture:i==5?a:b atIndex:1];
                if (i==6) [e setTexture:b atIndex:2];
                if (i==7) [e setBuffer:src offset:0 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(i==2?2:1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
                [e setTexture:nil atIndex:1];
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (i<2) CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
                else CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error);
            }
            CHECK(!std::memcmp(raw.data(),src.contents,raw.size()));
#if defined(XMETAL_APPLE_REFERENCE)
            for (unsigned i=0;i<64;++i) {
                const auto *p=raw.data()+from+i*unit;
                auto *q=guards.data()+to+i*unit;
                // BGRA decoding and the zyxw shader swizzle cancel out.
                for (unsigned j=0;j<4;++j) {
                    unsigned lane=format==MTLPixelFormatBGRA8Unorm ? j : j==0 ? 2 : j==2 ? 0 : j;
                    std::memcpy(q+j*unit/4,p+lane*unit/4,unit/4);
                }
            }
#endif
            CHECK(!std::memcmp(guards.data(),dst.contents,guards.size()));
        }
#if defined(XMETAL_APPLE_REFERENCE)
        std::puts("PASS native Metal 3 texture buffer formats, 6 dispatches and full guards");
#else
        CHECK(events.submissions==6 && events.waits==6);
        std::puts("PASS 6 xMetal texture buffer ISA and descriptor checks, 18 rejected dispatches");
#endif
    }
}
