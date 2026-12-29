// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <time.h>
#include <vector>
#ifdef XMETAL_APPLE_REFERENCE
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
#else
#import "xMetalRender.h"
#import "xMetalIOSurface.h"
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
#endif

namespace {
bool mipCheck(Device device, bool fp16, FILE *csv, uint64_t &fence)
{
    constexpr unsigned width=128, height=64, guard=128;
    const auto format=fp16 ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
    const char *name=fp16 ? "mip-rgba16f" : "mip-rgba8";
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:YES];
    desc.mipmapLevelCount=4;
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    auto image=[device newTextureWithDescriptor:desc];
    auto chain=[image newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                            levels:NSMakeRange(1,3) slices:NSMakeRange(0,1)];
    if (!image || !chain || chain.width!=64 || chain.height!=32 || chain.mipmapLevelCount!=3 ||
        chain.parentRelativeLevel!=1 || chain.parentTexture!=image) return false;
    const unsigned cpp=fp16 ? 8 : 4;
    std::vector<uint8_t> expected[4];
    for (unsigned n=0; n<4; ++n) {
        const unsigned w=width>>n, h=height>>n, row=w*cpp+64, side=n ? 1u<<(n-1) : 1;
        expected[n].assign(row*h+2*guard,0xa5);
        for (unsigned y=0; y<h; ++y) for (unsigned x=0; x<w; ++x) for (unsigned c=0; c<4; ++c) {
            unsigned sum=0;
            for (unsigned j=0; j<side; ++j) for (unsigned i=0; i<side; ++i)
                sum+=8+(8*(x*side+i)+16*(y*side+j)+32*c+(n ? 0 : 64))%192;
            const unsigned value=sum/(side*side);
            auto *pixel=expected[n].data()+guard+y*row+x*cpp;
            if (fp16) {
                const _Float16 v=_Float16(value/256.f);
                std::memcpy(pixel+c*2,&v,sizeof(v));
            } else pixel[c]=uint8_t(value);
        }
        std::vector<uint8_t> clear(n>=2 ? row*h : 0);
        [image replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:n
                   withBytes:n>=2 ? clear.data() : expected[n].data()+guard bytesPerRow:row];
    }
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto blit=[cmd blitCommandEncoder];
    if (!blit) return false;
    [blit generateMipmapsForTexture:chain];
    [blit endEncoding];
    auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    auto submitted=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.error || cmd.status!=MTLCommandBufferStatusCompleted) {
        std::fprintf(stderr,"%s %s\n",name,cmd.error.description.UTF8String ?: "");
        return false;
    }
#ifndef XMETAL_APPLE_REFERENCE
    if (!cmd.submittedFence || cmd.submittedFence==fence) return false;
    fence=cmd.submittedFence;
#endif
    unsigned pixels=0;
    for (unsigned n=0; n<4; ++n) {
        const unsigned w=width>>n, h=height>>n;
        std::vector<uint8_t> actual(expected[n].size(),0xa5);
        [image getBytes:actual.data()+guard bytesPerRow:w*cpp+64 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:n];
        auto mismatch=std::mismatch(actual.begin(),actual.end(),expected[n].begin());
        if (mismatch.first!=actual.end()) {
            std::fprintf(stderr,"%s fence=%llu level=%u byte=%zu got=%u expected=%u\n",name,fence,n,
                         size_t(mismatch.first-actual.begin()),*mismatch.first,*mismatch.second);
            return false;
        }
        pixels+=w*h;
    }
    return std::fprintf(csv,"%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",name,width,height,pixels,
                        submitted-start,done-submitted,fence)>0 && !std::fflush(csv);
}
}

int runMipChecks(Device d, Library, FILE *csv)
{
    uint64_t fence=0;
    for (bool fp16 : {false,true}) @autoreleasepool {
        if (!mipCheck(d,fp16,csv,fence)) {
            std::fprintf(stderr,"failed mip %s\n",fp16 ? "RGBA16F" : "RGBA8");
            return 15;
        }
    }
    return 0;
}
