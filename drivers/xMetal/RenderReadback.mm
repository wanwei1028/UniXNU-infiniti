// SPDX-License-Identifier: BSD-2-Clause-Patent
// The Mac build is independent of all xMetal code.
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Queue = id<MTLCommandQueue>;
using Command = id<MTLCommandBuffer>;
#else
#import "xMetalRender.h"
#include "RecordedWork.hpp"
#include "OwnedSurface.hpp"
#include <CommonCrypto/CommonDigest.h>
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Queue = xMetalCommandQueue *;
using Command = xMetalCommandBuffer *;
#endif
#include <vector>
#include <cmath>
#include <cstdio>
#include <cstring>
namespace {
constexpr unsigned offset=256;
constexpr unsigned char guard=0x9b;
constexpr unsigned char background[4]={9,23,47,157};
constexpr float vertices[][4]={
    {0,0,0,0}, {0,0,0,0}, {0,0,0,0}, {0,0,0,0},
    {-1,1,0,1}, {1,0,0,1}, {1,1,0,1}, {0,1,0,1}, {-1,-1,0,1}, {0,0,1,1}
};

bool wait(Command cmd)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (!cmd || cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"Command failed, code %ld\n",(long)cmd.error.code);
        return false;
    }
#ifndef XMETAL_APPLE_REFERENCE
    if (!cmd.submittedFence) return false;
#endif
    return true;
}

bool verify(const uint8_t *bytes, unsigned w, unsigned h, unsigned stride,
            bool bgra, bool scaled, bool tinted, bool print=true)
{
    auto mismatch=[&](unsigned x, unsigned y) {
        if (print) std::fprintf(stderr,"Pixel or padding mismatch at (%u,%u) in %ux%u\n",x,y,w,h);
        return false;
    };
    for (unsigned i=0; i<offset; i++)
        if (bytes[i]!=guard || bytes[offset+stride*h+i]!=guard) return mismatch(i,h);
    const double left=scaled?0.25:0.0, size=1-2*left;
    for (unsigned y=0; y<h; y++) {
        auto row=bytes+offset+y*stride;
        for (unsigned b=w*4; b<stride; b++) if (row[b]!=guard) return mismatch(b,y);
        for (unsigned x=0; x<w; x++) {
            const auto p=row+x*4;
            const double u=((x+0.5)/w-left)/size, v=((y+0.5)/h-left)/size;
            // Samples on the diagonal are on the excluded bottom/right edge.
            const bool outside=u<0 || v<0 || (2*x+1)*h+(2*y+1)*w>=2*w*h;
            if (outside) {
                if (std::memcmp(p,background,4)) return mismatch(x,y);
                continue;
            }
            const int r=bgra?2:0;
            if (p[3]!=255 || std::abs(p[r]-std::lround(255*(1-u-v)*(tinted?0.25:1)))>1 ||
                std::abs(p[1]-std::lround(255*u))>1 ||
                std::abs(p[2-r]-std::lround(255*v*(tinted?0.75:1)))>1)
                return mismatch(x,y);
        }
    }
    return true;
}

bool draw(Queue queue, Library library, MTLPixelFormat format, unsigned w, unsigned h,
          bool scaled, bool tinted, bool panel=false, bool surface=false)
{
    Device device=queue.device;
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageRenderTarget;
    auto image=[device newTextureWithDescriptor:d];
    // Match the packed display stride used on this board. The source
    // render target still has hardware padding. No display is opened.
    const unsigned stride=panel?w*4:(w*4+255)&~255u;
    const unsigned bytes=offset*2+stride*h;
    auto upload=[device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    auto dst=[device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    auto vbo=[device newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
    if (!image || !upload || !dst || !vbo) return false;
    std::memset(upload.contents,0xb6,bytes);
    std::memset(dst.contents,guard,bytes);
    for (unsigned y=0;y<h;y++) for (unsigned x=0;x<w;x++)
        std::memcpy(static_cast<uint8_t *>(upload.contents)+offset+y*stride+x*4,background,4);
    auto desc=[MTLRenderPipelineDescriptor new];
    desc.colorAttachments[0].pixelFormat=format;
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto vertex=[library newFunctionWithName:scaled?@"projectScaled":@"passVertex"];
    auto fragment=[library newFunctionWithName:tinted?@"shadeTint":@"passFragment"];
    if (!vertex || !fragment) return false;
#ifdef XMETAL_APPLE_REFERENCE
    desc.vertexFunction=vertex;
    desc.fragmentFunction=fragment;
    pass.colorAttachments[0].texture=image;
#endif
    auto layout=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0; i<2; i++) {
        layout.attributes[i].format=MTLVertexFormatFloat4;
        layout.attributes[i].offset=16*i;
        layout.attributes[i].bufferIndex=0;
    }
    layout.layouts[0].stride=32;
    desc.vertexDescriptor=layout;
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    auto state=[device newRenderPipelineStateWithDescriptor:desc error:&error];
#else
    auto state=[device newRenderPipelineStateWithDescriptor:desc vertexFunction:vertex
                                           fragmentFunction:fragment error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr,"Pipeline failed, code %ld\n",(long)error.code);
        return false;
    }
    auto size=MTLSizeMake(w,h,1);
    auto origin=MTLOriginMake(0,0,0);
    auto write=[queue commandBuffer];
    auto a=[write blitCommandEncoder];
    if (!a) return false;
    [a copyFromBuffer:upload sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:0
         sourceSize:size toTexture:image destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [a endEncoding];
    if (!wait(write)) return false;
    auto render=[queue commandBuffer];
#ifdef XMETAL_APPLE_REFERENCE
    auto e=[render renderCommandEncoderWithDescriptor:pass];
#else
    auto e=[render renderCommandEncoderWithDescriptor:pass colorTexture:image];
#endif
    if (!e) return false;
    [e setRenderPipelineState:state];
    [e setVertexBuffer:vbo offset:32 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
    [e endEncoding];
    if (!wait(render)) return false;
#ifdef XMETAL_APPLE_REFERENCE
    if (surface) return false;
#else
    using namespace xmetal::driver;
    std::unique_ptr<OwnedSurface> snapshot;
    Completion copied;
    if (surface) {
        if (!panel || stride!=OwnedSurface::pixelRowBytes || h!=OwnedSurface::height ||
            format!=MTLPixelFormatBGRA8Unorm) return false;
        const auto result=Session::copyRetiredDraw(*image.backing,render.submittedFence,snapshot,copied);
        if (result || !snapshot || !copied.retired || !copied.fence) {
            std::fprintf(stderr,"Private IOSurface transfer failed, status=%#x\n",unsigned(result));
            return false;
        }
    }
#endif
    auto read=[queue commandBuffer];
    auto b=[read blitCommandEncoder];
    if (!b) return false;
    [b copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
              toBuffer:dst destinationOffset:offset destinationBytesPerRow:stride destinationBytesPerImage:0];
    [b endEncoding];
    if (!wait(read)) return false;
    auto result=static_cast<const uint8_t *>(dst.contents);
    const bool bgra=format==MTLPixelFormatBGRA8Unorm;
    if (!verify(result,w,h,stride,bgra,scaled,tinted)) return false;
#ifndef XMETAL_APPLE_REFERENCE
    if (surface) {
        if (read.submittedFence==copied.fence || read.submittedFence==render.submittedFence) return false;
        // The second copy uses an independent owned BO. Its pixels and
        // guards were verified above. Hash only the visible row bytes.
        OwnedSurface::Digest packed{}, visible{};
        if (!CC_SHA256(result+offset,CC_LONG(stride*h),packed.data()) ||
            !snapshot->readbackPixelSHA256(visible) || packed!=visible) {
            std::fputs("IOSurface and packed buffer pixels disagree\n",stderr);
            return false;
        }
        std::printf("PASS private IOSurface draw=%llu copy=%llu packed=%llu visible=%u bytes\n",
            render.submittedFence,copied.fence,read.submittedFence,stride*h);
    }
#else
    // Change guard bytes and both a covered and a background sample.
    std::vector<uint8_t> scratch(bytes);
    for (unsigned i : {0u,offset+(h/3)*stride+(w/3)*4+3,offset+(h-1)*stride+(w-1)*4,bytes-1}) {
        std::memcpy(scratch.data(),result,bytes);
        scratch[i]^=0xff;
        if (verify(scratch.data(),w,h,stride,bgra,scaled,tinted,false)) return false;
    }
#endif
    return true;
}
} // namespace

int main(int argc, char **argv)
{
    if (argc!=3) return 2;
    const bool surface=!std::strcmp(argv[1],"--verify-owned-frame");
    if (!surface && std::strcmp(argv[1],"--verify-triangle")) return 2;
#ifdef XMETAL_APPLE_REFERENCE
    if (surface) return 2;
#endif
    @autoreleasepool {
        NSError *error=nil;
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[2]]];
        if (!data.length) return 3;
#ifdef XMETAL_APPLE_REFERENCE
        Device d=MTLCreateSystemDefaultDevice();
        if (!d) return 4;
        std::printf("Reference on %s\n",d.name.UTF8String);
#else
        Device d=[xMetalDevice openWithError:&error];
        if (!d || d.chipID!=0x44050a31 || !d.registryID || error) return 4;
        std::printf("xMetal registryID=0x%llx\n",(unsigned long long)d.registryID);
#endif
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        Library lib=[d newLibraryWithData:bytes error:&error];
        Queue q=[d newCommandQueue];
        if (!lib || error || !q) return 5;
        constexpr unsigned width=1272, height=2772;
        if (surface) {
            return draw(q,lib,MTLPixelFormatBGRA8Unorm,width,height,false,true,true,true) ? 0 : 8;
        }
        unsigned n=0,pixels=0;
        for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm})
            for (bool scaled : {false,true})
                for (bool tinted : {false,true})
                    for (unsigned w : {64u,65u,80u}) @autoreleasepool {
                        const unsigned h=w==64?64:w==65?13:48;
                        if (!draw(q,lib,format,w,h,scaled,tinted)) {
                            std::fprintf(stderr,"Failed format=%lu scale=%d tint=%d w=%u h=%u\n",
                                         (unsigned long)format,scaled,tinted,w,h);
                            return 6;
                        }
                        ++n;
                        pixels+=w*h;
                    }
        @autoreleasepool {
            if (!draw(q,lib,MTLPixelFormatBGRA8Unorm,width,height,false,true,true)) {
                std::fputs("Failed full-frame BGRA readback\n",stderr);
                return 7;
            }
        }
        std::printf("PASS %u x %u BGRA, %u bytes per row, offscreen only\n",width,height,4*width);
        std::printf("PASS %u triangles, %u pixels, load/store, padding and guards\n",n,pixels);
    }
}
