// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <time.h>
#include <vector>
#ifdef XMETAL_APPLE_REFERENCE
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Queue = id<MTLCommandQueue>;
#else
#import "xMetalTile.h"
#import "xMetalIOSurface.h"
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Queue = xMetalCommandQueue *;
#endif

unsigned checkTile(Device device, Queue queue, Library lib, MTLPixelFormat format,
                   unsigned scale, unsigned width, unsigned height, unsigned offset, uint16_t gain, FILE *csv)
{
    auto pipeline=[MTLTileRenderPipelineDescriptor new];
    auto function=[lib newFunctionWithName:scale==1?@"gatherPixels":@"averageQuad"];
    pipeline.colorAttachments[0].pixelFormat=format;
    pipeline.threadgroupSizeMatchesTileSize=NO;
    pipeline.rasterSampleCount=1;
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    pipeline.tileFunction=function;
    auto state=[device newRenderPipelineStateWithTileDescriptor:pipeline options:MTLPipelineOptionNone
                                                   reflection:nil error:&error];
#else
    auto state=[device newRenderPipelineStateWithTileDescriptor:pipeline tileFunction:function error:&error];
#endif
    if (error) NSLog(@"%@",error);
    if (!state || error || state.threadgroupSizeMatchesTileSize) return 0;
    auto texture=[&](unsigned w,unsigned h,MTLTextureUsage usage) {
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
        d.storageMode=MTLStorageModeShared;
        d.usage=usage;
        return [device newTextureWithDescriptor:d];
    };
    const uint16_t origin[]={uint16_t(offset),uint16_t(2*offset)};
    const unsigned dx=origin[0],dy=origin[1];
    const unsigned dw=width/scale+2*dx,dh=height/scale+2*dy;
    auto src=texture(width,height,MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead);
    auto dst=texture(dw,dh,MTLTextureUsageShaderWrite);
    if (!src || !dst) return 0;
    std::vector<uint8_t> image(width*height*4),out(dw*dh*4,253);
    for (unsigned y=0;y<height;++y)
        for (unsigned x=0;x<width;++x)
            for (unsigned c=0;c<4;++c)
                image[4*(y*width+x)+c]=8*((5*x+3*y+7*c+(x>>4)+2*(y>>4))%25);
    [src replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:image.data() bytesPerRow:4*width];
    [dst replaceRegion:MTLRegionMake2D(0,0,dw,dh) mipmapLevel:0 withBytes:out.data() bytesPerRow:4*dw];
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.tileWidth=pass.tileHeight=16;
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto cmd=[queue commandBuffer];
#ifdef XMETAL_APPLE_REFERENCE
    pass.colorAttachments[0].texture=src;
    auto render=[cmd renderCommandEncoderWithDescriptor:pass];
#else
    auto render=[cmd tileRenderCommandEncoderWithDescriptor:pass colorTexture:src];
#endif
    if (!render || render.tileWidth!=16 || render.tileHeight!=16) return 0;
    [render setRenderPipelineState:state];
    [render setTileTexture:dst atIndex:scale==1?2:3];
    [render setTileBytes:origin length:4 atIndex:scale==1?4:1];
    [render setTileBytes:&gain length:2 atIndex:scale==1?1:5];
    [render dispatchThreadsPerTile:MTLSizeMake(8,8,1)];
    [render endEncoding];
    auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.error) NSLog(@"%@",cmd.error);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) return 0;
    uint64_t fence=0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return 0;
#endif
    [dst getBytes:out.data() bytesPerRow:4*dw fromRegion:MTLRegionMake2D(0,0,dw,dh) mipmapLevel:0];
    std::vector<uint8_t> preserved(image.size(),254);
    [src getBytes:preserved.data() bytesPerRow:4*width fromRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0];
    if (image!=preserved) return 0;
    for (unsigned y=0;y<dh;++y) for (unsigned x=0;x<dw;++x) for (unsigned c=0;c<4;++c) {
        const auto actual=out[4*(y*dw+x)+c];
        const bool touched=x>=dx && y>=dy && x<dx+width/scale && y<dy+height/scale;
        if (!touched) { if (actual!=253) return 0; continue; }
        unsigned total=0;
        for (unsigned row=0;row<scale;++row) for (unsigned col=0;col<scale;++col) {
            const auto px=(x-dx)*scale+col,py=(y-dy)*scale+row;
            total+=image[4*(py*width+px)+c];
        }
        const unsigned expected=total/(scale*scale)/(c<3 && gain==0x3800?2:1);
        if (actual!=expected)
            std::fprintf(stderr,"scale %u %ux%u (%u,%u,%u) actual %u expected %u\n",
                         scale,width,height,x,y,c,actual,expected);
        if (actual!=expected) return 0;
    }
    if (csv) {
        std::fprintf(csv,"tile-%s-%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",scale==1?"gather":"average",
                     format==MTLPixelFormatRGBA8Unorm?"rgba":"bgra",width/scale,height/scale,
                     width*height/(scale*scale),submit-start,done-submit,fence);
        std::fflush(csv);
    }
    return unsigned(out.size()+preserved.size());
}

static int runTiles(Device device, Library lib, FILE *csv, unsigned &checked)
{
    auto queue=[device newCommandQueue];
    for (auto fmt:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm})
        for (unsigned scale:{1u,2u}) @autoreleasepool {
            auto n=checkTile(device,queue,lib,fmt,scale,256,128,3,0x3800,csv);
            if (!n) {
                std::fprintf(stderr,"failed tile format %lu scale %u\n",(unsigned long)fmt,scale);
                return 12;
            }
            checked+=n;
        }
    return 0;
}

int runTileChecks(Device device, Library lib, FILE *csv)
{
    unsigned checked=0;
    return runTiles(device,lib,csv,checked);
}

#ifdef XMETAL_APPLE_REFERENCE
NSDictionary *checkSystemTiles(Device device, NSString *path)
{
    auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    NSError *error=nil;
    auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    if (!lib) return @{@"verified":@NO, @"stage":@"library", @"error":error.localizedDescription ?: @""};
    unsigned checked=0;
    bool ok=!runTiles(device,lib,nullptr,checked);
    return @{@"verified":@(ok), @"stage":ok?@"verified":@"dispatch", @"checkedBytes":@(checked),
             @"elapsedNs":@(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-start)};
}
#endif
