// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <array>
#include <cstdio>
#include <cstring>
#include <time.h>
#include <vector>
#include "PathBlit.hpp"
#ifdef XMETAL_APPLE_REFERENCE
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
#else
#import "xMetalRender.h"
#import "xMetalIOSurface.h"
#import "System/LibraryFiles.h"
@interface xMetalTexture (Wave1Storage)
- (instancetype)initWithStorage:(xMetalBuffer *)storage descriptor:(MTLTextureDescriptor *)descriptor
                    bytesPerRow:(NSUInteger)bytesPerRow;
- (NSUInteger)bytesPerRow;
@end
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
bool runBinning(Device, Library, FILE *);
#endif
int runPrivateChecks(Device, Library, FILE *);
int runTileChecks(Device, Library, FILE *);
int runMipChecks(Device, Library, FILE *);
#include "FilterChecks.hpp"
#include "FrameLoop.h"

namespace {
constexpr unsigned w = 256, h = 128;
constexpr auto format = MTLPixelFormatBGRA8Unorm;
using Color = std::array<uint8_t,4>;

bool check(Device d, Library lib, unsigned n, bool stencil, FILE *csv)
{
    auto texture = [&](MTLPixelFormat f, unsigned samples, MTLStorageMode storage) {
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
        desc.storageMode = storage;
        desc.sampleCount = samples;
        desc.textureType = samples == 1 ? MTLTextureType2D : MTLTextureType2DMultisample;
        desc.usage = MTLTextureUsageRenderTarget;
        return [d newTextureWithDescriptor:desc];
    };
    const auto z = stencil ? MTLPixelFormatStencil8 : MTLPixelFormatDepth32Float;
    auto output = texture(format,1,MTLStorageModeShared);
    auto target = n == 1 ? output : texture(format,n,MTLStorageModeMemoryless);
    auto attachment = texture(z,n,MTLStorageModeMemoryless);
    if (!target || !output || !attachment) return false;
    auto v = [lib newFunctionWithName:@"canvas"], f = [lib newFunctionWithName:@"resetColor"];
    if (!v || !f) return false;
    auto pipeline = [&](bool write) {
        auto p = [MTLRenderPipelineDescriptor new];
        p.rasterSampleCount = n;
        auto c = p.colorAttachments[0];
        c.pixelFormat = format;
        if (stencil) {
            p.stencilAttachmentPixelFormat = z;
            c.writeMask = write ? MTLColorWriteMaskRed | MTLColorWriteMaskGreen : MTLColorWriteMaskNone;
            c.blendingEnabled = write;
            c.destinationRGBBlendFactor = MTLBlendFactorOne;
        } else p.depthAttachmentPixelFormat = z;
        NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
        p.vertexFunction = v;
        p.fragmentFunction = f;
        auto state = [d newRenderPipelineStateWithDescriptor:p error:&error];
#else
        auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:v fragmentFunction:f error:&error];
#endif
        if (!state) std::fprintf(stderr,"pipeline %s\n",error.description.UTF8String ?: "unavailable");
        return state;
    };
    auto draw = pipeline(true), mask = stencil ? pipeline(false) : draw;
    if (!draw || !mask) return false;
    constexpr auto clear = MTLClearColor{0,0.25,1,1};
    const auto store = n == 1 ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
#ifdef XMETAL_APPLE_REFERENCE
    auto p = [MTLRenderPassDescriptor renderPassDescriptor];
    auto c = p.colorAttachments[0];
    c.texture = target;
    c.loadAction = MTLLoadActionClear;
    c.clearColor = clear;
    c.storeAction = store;
    if (n != 1) c.resolveTexture = output;
    if (stencil) {
        p.stencilAttachment.texture = attachment;
        p.stencilAttachment.loadAction = MTLLoadActionClear;
        p.stencilAttachment.storeAction = MTLStoreActionDontCare;
        p.stencilAttachment.clearStencil = 0;
    } else {
        p.depthAttachment.texture = attachment;
        p.depthAttachment.loadAction = MTLLoadActionClear;
        p.depthAttachment.storeAction = MTLStoreActionDontCare;
        p.depthAttachment.clearDepth = 0.5;
    }
#else
    auto p = [xMetalRenderPassDescriptor new];
    p.colorTexture = target;
    p.loadAction = MTLLoadActionClear;
    p.clearColor = clear;
    p.storeAction = store;
    if (n != 1) p.resolveTexture = output;
    if (stencil) p.stencilTexture = attachment;
    else {
        p.depthTexture = attachment;
        p.clearDepth = 0.5;
    }
#endif
    auto cmd = [[d newCommandQueue] commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:p];
    if (!enc) return false;
    for (unsigned i=0; i<2; ++i) {
        auto ds = [MTLDepthStencilDescriptor new];
        if (stencil) {
            auto s = [MTLStencilDescriptor new];
            s.stencilCompareFunction = i ? MTLCompareFunctionEqual : MTLCompareFunctionAlways;
            s.depthStencilPassOperation = i ? MTLStencilOperationKeep : MTLStencilOperationReplace;
            ds.frontFaceStencil = ds.backFaceStencil = s;
            [enc setStencilReferenceValue:0x35];
        } else {
            ds.depthWriteEnabled = YES;
            ds.depthCompareFunction = MTLCompareFunctionLess;
            [enc setViewport:MTLViewport{0,0,w,h,i ? 0.0 : 0.75,1}];
        }
        auto tests = [d newDepthStencilStateWithDescriptor:ds];
        if (!tests) return false;
        [enc setDepthStencilState:tests];
        [enc setRenderPipelineState:i ? draw : mask];
        [enc setScissorRect:MTLScissorRect{0,0,(stencil != bool(i)) ? w/2 : w,h}];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    [enc endEncoding];
    const auto begin = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submitted = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"completion %lu %s\n",(unsigned long)cmd.status,cmd.error.description.UTF8String ?: "");
        return false;
    }
    uint64_t fence = 0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence = cmd.submittedFence)) return false;
#endif
    constexpr size_t guard = 256, stride = w*4+64;
    std::vector<uint8_t> pixels(stride*h+2*guard,0x69);
    [output getBytes:pixels.data()+guard bytesPerRow:stride fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    const Color left = stencil ? Color{255,160,64,255} : Color{223,96,64,255};
    const Color right{255,64,0,255};
    for (size_t i=0; i<pixels.size(); ++i) {
        const auto x = (i-guard)%stride;
        uint8_t want = 0x69;
        if (i>=guard && i<guard+stride*h && x<4*w) want = (x<2*w ? left : right)[x%4];
        if (pixels[i]!=want) {
            std::fprintf(stderr,"byte %zu got %u expected %u\n",i,pixels[i],want);
            return false;
        }
    }
    std::fprintf(csv,"%s,%u,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",stencil ? "stencil-blend" : "depth",
                 n,w,h,w*h,submitted-begin,done-submitted,fence);
    return true;
}

bool colorTarget(Device d, Library lib, MTLPixelFormat fmt, FILE *csv, bool compact=false)
{
    const unsigned w=compact ? 1272 : 256, h=compact ? 2772 : 128;
    const bool wide=fmt==MTLPixelFormatRGBA16Float, blue=fmt==MTLPixelFormatBGRA8Unorm_sRGB;
    const char *name=compact ? "rgha-10176" : wide ? "rgba16float" : blue ? "bgra8-srgb" : "rgba8-srgb";
    auto fail=[&](const char *stage) {
        std::fprintf(stderr,"%s failed %s\n",name,stage);
        return false;
    };
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto out=compact ? nil : [d newTextureWithDescriptor:td];
#ifndef XMETAL_APPLE_REFERENCE
    constexpr NSUInteger pitch=10176, bytes=28209152;
    xMetalBuffer *storage=nil;
    if (compact) {
        if (!wide || w*8!=pitch || pitch*h+1280!=bytes) return fail("geometry");
        storage=[d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        if (!storage || storage.length!=bytes || !storage.contents) return fail("shared buffer");
        std::memset(storage.contents,0x69,bytes);
        td.usage |= MTLTextureUsageShaderRead;
        td.allowGPUOptimizedContents=NO;
        out=[[xMetalTexture alloc] initWithStorage:storage descriptor:td bytesPerRow:pitch];
        if (!out || out.bytesPerRow!=pitch || out.allocatedSize!=bytes ||
            out.storageMode!=MTLStorageModeShared) return fail("linear texture");
    }
#endif
    if (!out) return fail("target");
    auto v=[lib newFunctionWithName:@"canvas"], f=[lib newFunctionWithName:@"resetColor"];
    if (!v || !f) return fail("shaders");
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat=fmt;
    constexpr MTLClearColor clear{-0.5,0.5,2,0.25};
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction=v;
    pd.fragmentFunction=f;
    auto state=[d newRenderPipelineStateWithDescriptor:pd error:&error];
    auto p=[MTLRenderPassDescriptor renderPassDescriptor];
    auto c=p.colorAttachments[0];
    c.texture=out;
    c.loadAction=MTLLoadActionClear;
    c.clearColor=clear;
    c.storeAction=MTLStoreActionStore;
#else
    auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
    auto p=[xMetalRenderPassDescriptor new];
    p.colorTexture=out;
    p.loadAction=MTLLoadActionClear;
    p.clearColor=clear;
    p.storeAction=MTLStoreActionStore;
#endif
    if (!state || error) {
        std::fprintf(stderr,"%s pipeline %s\n",name,error.description.UTF8String ?: "failed");
        return false;
    }
    auto cmd=[[d newCommandQueue] commandBuffer];
    if (!cmd) return fail("command buffer");
    auto e=[cmd renderCommandEncoderWithDescriptor:p];
    if (!e) return fail("render encoder");
    [e setRenderPipelineState:state];
    [e setScissorRect:MTLScissorRect{0,0,w/2,h}];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [e endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"%s completion %s\n",name,cmd.error.description.UTF8String ?: "failed");
        return false;
    }
    uint64_t fence=0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return fail("fence");
    if (compact) {
        auto data=static_cast<const uint8_t *>(storage.contents);
        if (!data) return fail("retired buffer");
        for (NSUInteger i=pitch*h;i<bytes;++i) if (data[i]!=0x69) {
            std::fprintf(stderr,"%s tail byte %zu got %u expected 105\n",name,size_t(i),data[i]);
            return false;
        }
    }
#endif
    constexpr uint16_t fp[][4]={{0x3400,0x3600,0x3b00,0x3c00},{0xb800,0x3800,0x4000,0x3400}};
    constexpr Color srgb[]={{137,165,240,255},{0,188,255,64}};
    const unsigned bpp=wide?8:4, stride=bpp*w+128, guard=256;
    std::vector<uint8_t> data(guard*2+stride*h,0x69);
    [out getBytes:data.data()+guard bytesPerRow:stride fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    for (size_t i=0;i<data.size();++i) {
        const auto x=(i-guard)%stride;
        uint8_t want=0x69;
        if (i>=guard && i<guard+stride*h && x<bpp*w) {
            const bool half=x>=bpp*w/2;
            const auto channel=x%4;
            want=wide ? reinterpret_cast<const uint8_t *>(fp[half])[x%8] :
                        srgb[half][blue && !(channel&1) ? 2-channel : channel];
        }
        if (data[i]!=want) {
            std::fprintf(stderr,"%s byte %zu got %u expected %u\n",name,i,data[i],want);
            return false;
        }
    }
    std::fprintf(csv,"%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",name,w,h,w*h,submit-start,done-submit,fence);
    return true;
}

bool slotCheck(Device d, Library lib, slots::Test test, FILE *csv)
{
    static_assert(w==slots::width && h==slots::height);
    const bool lut=test==slots::Lookup, mrt=test==slots::FetchMRT;
    const char *name=test==slots::UInt16 ? "rg16uint" : test==slots::UInt32 ? "rg32uint" :
                     test==slots::Face ? "front-facing" : mrt ? "mrt-fetch" :
                     lut ? "lut-fetch" : test==slots::Sparse ? "sparse-3-7" : "mrt8";
    slots::Result r;
    if (!slots::draw(d,lib,test,r)) return false;
    const unsigned n=lut || mrt || test==slots::UInt32 ? 2 : 1;
    constexpr unsigned guard=16;
    const unsigned stride=w*n+guard;
    std::vector<uint32_t> data(h*stride+2*guard,0xbedabedau);
    [r.output getBytes:data.data()+guard bytesPerRow:stride*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    for (unsigned i=0;i<data.size();++i) {
        uint32_t expected=0xbedabedau;
        unsigned x=(i-guard)%stride;
        if (i>=guard && i<guard+h*stride && x<w*n) {
            const bool drawn=x<w*n/2;
            expected=lut ? (drawn ? 0x3800b800 : x%2 ? 0x3c00 : 0x3400) :
                           (drawn ? 0x3f400000 : 0xc0200000);
            if (test==slots::Face) expected=drawn ? 0x38003c00 : 0x3800bc00;
            const unsigned y=(i-guard)/stride;
            if (test==slots::UInt16) expected=drawn ? ((62001+y)<<16)|(5000+x) : (222<<16)|111;
            if (test==slots::UInt32) expected=drawn ? (x%2 ? 0xb6123500+y : 0x28123456+x/2) : (x%2 ? 222 : 111);
            if (mrt) {
                const bool both=(i-guard)<2;
                expected=!drawn ? (x%2 ? 0x3c003c00 : 0) :
                         x%2 ? (both ? 0x3c003400 : 0x3a003400) : (both ? 0x3a003800 : 0x38003800);
            }
        }
        if (data[i]!=expected) {
            std::fprintf(stderr,"%s word %u got %08x expected %08x\n",name,i,data[i],expected);
            return false;
        }
    }
    std::fprintf(csv,"%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",name,w,h,w*h,r.commit,r.wait,r.fence);
    std::fflush(csv);
    return true;
}

bool pathRect(Device d, Library lib, NSString *precision, FILE *csv)
{
    auto vs=[lib newFunctionWithName:[@"path_rect_vert_" stringByAppendingString:precision]];
    auto fs=[lib newFunctionWithName:[@"path_rect_frag_" stringByAppendingString:precision]];
    if (!vs || !fs) return false;
    constexpr unsigned dim=256, guard=16, pitch=dim+guard;
    constexpr auto fmt=MTLPixelFormatR32Float;
    auto pd=[MTLRenderPipelineDescriptor new];
    pd.colorAttachments[2].pixelFormat=fmt;
    pd.colorAttachments[2].writeMask=MTLColorWriteMaskRed;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:dim height:dim mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto target=[d newTextureWithDescriptor:td];
    if (!target) return false;
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction=vs;
    pd.fragmentFunction=fs;
    auto state=[d newRenderPipelineStateWithDescriptor:pd error:&error];
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    auto color=pass.colorAttachments[2];
    color.texture=target;
    color.loadAction=MTLLoadActionClear;
    color.clearColor=MTLClearColor{};
    color.storeAction=MTLStoreActionStore;
#else
    auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
    auto pass=[xMetalRenderPassDescriptor new];
    [pass setColorTexture:target resolveTexture:nil loadAction:MTLLoadActionClear
              storeAction:MTLStoreActionStore clearColor:MTLClearColor{} atIndex:2];
#endif
    if (!state || error) {
        std::fprintf(stderr,"path PSO %s\n",error.description.UTF8String ?: "unavailable");
        return false;
    }
    alignas(16) const float mvp[16]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
    alignas(16) const float size[4]={dim,dim,0,0};
    const float rect[5]={-.5f,.5f,.5f,-.5f,1};
    auto table=[d newBufferWithBytes:rect length:sizeof(rect) options:MTLResourceStorageModeShared];
    auto cmd=[[d newCommandQueue] commandBuffer];
    auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
    if (!table || !enc) return false;
    [enc setRenderPipelineState:state];
    [enc setVertexBuffer:table offset:0 atIndex:1];
    [enc setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
    [enc setVertexBytes:size length:sizeof(size) atIndex:5];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
    [enc endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"path draw %s\n",cmd.error.description.UTF8String ?: "incomplete");
        return false;
    }
    uint64_t fence=0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return false;
#endif
    std::vector<uint32_t> pixels(pitch*dim+2*guard,0xdeadbeef);
    [target getBytes:pixels.data()+guard bytesPerRow:pitch*4 fromRegion:MTLRegionMake2D(0,0,dim,dim) mipmapLevel:0];
    for (unsigned i=0;i<pixels.size();++i) {
        const unsigned x=(i-guard)%pitch, y=(i-guard)/pitch;
        const bool center=x>=64 && x<192 && y>=64 && y<192;
        const uint32_t want=x>=dim || y>=dim ? 0xdeadbeef : center ? 0x3f800000 : 0;
        if (pixels[i]!=want) {
            std::fprintf(stderr,"path %s word %u got %08x expected %08x\n",precision.UTF8String,i,pixels[i],want);
            return false;
        }
    }
    std::fprintf(csv,"qc-path-%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",precision.UTF8String,dim,dim,dim*dim,
                 submit-start,done-submit,fence);
    std::fflush(csv);
    static_assert(dim==slots::pathSize);
    slots::PathResult r;
    if (!slots::pathBlit(d,lib,precision,target,r)) return false;
    constexpr uint32_t layers[][2][2]={{{0x30003800,0x3c003400},{0x00003400,0x34003800}},
                                       {{0x34003c00,0x3c003800},{0x00003800,0x34003c00}}};
    for (unsigned j=0;j<3;++j) {
        const unsigned n=j==2 ? 1 : 2;
        auto t=j==2 ? target : j==1 ? r.secondary : r.output;
        pixels.assign(pitch*dim*n+2*guard,0xdeadbeef);
        [t getBytes:pixels.data()+guard bytesPerRow:pitch*4*n fromRegion:MTLRegionMake2D(0,0,dim,dim) mipmapLevel:0];
        for (unsigned i=0;i<pixels.size();++i) {
            const unsigned k=(i-guard)/n,x=k%pitch,y=k/pitch;
            const bool center=x>=64 && x<192 && y>=64 && y<192;
            const uint32_t expected=x>=dim || y>=dim ? 0xdeadbeef :
                                    center && j<2 ? layers[j][x>=128][i%2] : 0;
            if (pixels[i]!=expected) {
                std::fprintf(stderr,"path_blit %s slot %u word %u got %08x expected %08x\n",
                             precision.UTF8String,j,i,pixels[i],expected);
                return false;
            }
        }
    }
    std::fprintf(csv,"qc-blit-%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",precision.UTF8String,dim,dim,3*dim*dim,
                 r.commit,r.wait,r.fence);
    return true;
}

bool feedback(Device d, Library lib, unsigned mode, FILE *csv, unsigned indexBits=0)
{
    constexpr auto rgba = MTLPixelFormatRGBA8Unorm;
    auto q = [d newCommandQueue];
    auto v = [lib newFunctionWithName:@"airQuad"], f = [lib newFunctionWithName:@"airDestination"];
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = rgba;
    NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction = v;
    pd.fragmentFunction = f;
    auto pipeline = [d newRenderPipelineStateWithDescriptor:pd error:&error];
#else
    auto pipeline = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!pipeline || error || !q) {
        std::fprintf(stderr,"feedback pipeline %s\n",error.description.UTF8String ?: "unavailable");
        return false;
    }
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rgba width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeShared;
    auto shared = [d newTextureWithDescriptor:td];
    td.storageMode = MTLStorageModePrivate;
    td.allowGPUOptimizedContents = YES;
    auto image = mode==2 ? [d newTextureWithDescriptor:td] : shared;
    if (!image || !shared) return false;
    constexpr size_t guard = 256, stride = w*4+64;
    std::vector<uint8_t> bytes(stride*h + 2*guard,0x69);
    const auto region = MTLRegionMake2D(0,0,w,h);
    auto pattern=[](size_t x, size_t y) { return uint8_t(x*73 + y*37 + (x>>3)); };
    for (unsigned y=0; y<h; ++y)
        for (unsigned x=0; x<4*w; ++x) bytes[guard + y*stride + x] = pattern(x,y);
    [shared replaceRegion:region mipmapLevel:0 withBytes:bytes.data()+guard bytesPerRow:stride];
    auto transfer = [&](bool upload) {
        if (image==shared) return true;
        auto copy = [q commandBuffer];
        auto enc = [copy blitCommandEncoder];
        if (!enc) return false;
        [enc copyFromTexture:upload ? shared : image toTexture:upload ? image : shared];
        [enc endEncoding];
        [copy commit];
        [copy waitUntilCompleted];
        return copy.status==MTLCommandBufferStatusCompleted && !copy.error;
    };
    if (!transfer(true)) return false;
    auto cmd = [q commandBuffer];
#ifdef XMETAL_APPLE_REFERENCE
    auto p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = image;
    p.colorAttachments[0].loadAction = MTLLoadActionLoad;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
#else
    auto p = [xMetalRenderPassDescriptor new];
    p.colorTexture = image;
    p.loadAction = MTLLoadActionLoad;
    p.storeAction = MTLStoreActionStore;
    p.executionMode = mode==0 ? xMetalRenderModeSysmem : mode==1 ? xMetalRenderModeGmem : xMetalRenderModeGmemCompressed;
#endif
    auto enc = [cmd renderCommandEncoderWithDescriptor:p];
    if (!enc) return false;
    [enc setRenderPipelineState:pipeline];
    alignas(16) float clip[]{2,2,-1,-1};
    float alpha = 1;
    [enc setVertexBytes:clip length:sizeof(clip) atIndex:5];
    [enc setFragmentBytes:&alpha length:sizeof(alpha) atIndex:3];
    if (indexBits==16) {
        const uint16_t tri[]{0,10,11,12};
        auto indices=[d newBufferWithBytes:tri length:sizeof(tri) options:MTLResourceStorageModeShared];
        if (!indices) return false;
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
                       indexBuffer:indices indexBufferOffset:2 instanceCount:1 baseVertex:-10 baseInstance:0];
    } else if (indexBits==32) {
        const uint32_t strip[]{1,0,2,UINT32_MAX,1,2,0};
        auto indices=[d newBufferWithBytes:strip length:sizeof(strip) options:MTLResourceStorageModeShared];
        if (!indices) return false;
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangleStrip indexCount:6 indexType:MTLIndexTypeUInt32
                       indexBuffer:indices indexBufferOffset:4];
    } else [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc setScissorRect:MTLScissorRect{w/4,h/4,w/2,h/2}];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    const auto start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submitted = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.error || cmd.status != MTLCommandBufferStatusCompleted || !transfer(false)) return false;
    uint64_t fence = 0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return false;
#endif
    std::fill(bytes.begin(),bytes.end(),0x69);
    [shared getBytes:bytes.data()+guard bytesPerRow:stride fromRegion:region mipmapLevel:0];
    for (size_t i=0; i<bytes.size(); ++i) {
        const auto x = (i-guard)%stride, y = (i-guard)/stride;
        const bool twice = x>=w && x<3*w && y>=h/4 && y<3*h/4;
        const auto want = x<4*w && y<h ? pattern(twice ? x : x^3,y) : 0x69;
        if (bytes[i]!=want) {
            std::fprintf(stderr,"feedback %u index=%u byte %zu got %u expected %d fence=%llu start_ns=%llu done_ns=%llu\n",
                         mode,indexBits,i,bytes[i],want,fence,start,done);
            return false;
        }
    }
    constexpr const char *modes[]{"fetch-sysmem","fetch-gmem","fetch-ubwc6"};
    const auto name=indexBits==16 ? "indexed16" : indexBits==32 ? "indexed32" : modes[mode];
    std::fprintf(csv,"%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",name,w,h,w*h,submitted-start,done-submitted,fence);
    return true;
}
}

int runRenderChecks(NSString *path, FILE *csv, NSString *quartzcore, FILE *frames)
{
    NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
    Device d = MTLCreateSystemDefaultDevice();
#else
    Device d = [xMetalDevice openWithError:&error];
    if (!d || error || d.chipID != 0x44050a31 || !d.registryID) return 3;
    std::printf("xMetal registryID=0x%llx\n",d.registryID);
#endif
    auto lib = [d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    if (!lib || error) return 4;
    std::fputs("case,samples,width,height,pixels,commit_ns,wait_ns,fence,binning_fence,result\n",csv);
#ifndef XMETAL_APPLE_REFERENCE
    @autoreleasepool {
        if (!colorTarget(d,lib,MTLPixelFormatRGBA16Float,csv,true)) return 20;
    }
#endif
    for (unsigned n : {1u,2u,4u}) {
        if (![d supportsTextureSampleCount:n]) return 5;
        for (bool stencil : {false,true}) @autoreleasepool {
            if (!check(d,lib,n,stencil,csv)) {
                std::fprintf(stderr,"failed %s samples=%u\n",stencil ? "stencil-blend" : "depth",n);
                return 6;
            }
        }
    }
    for (unsigned mode=0; mode<3; ++mode) @autoreleasepool {
#ifdef XMETAL_APPLE_REFERENCE
        if (mode==1) continue;
#endif
        if (!feedback(d,lib,mode,csv)) {
            std::fprintf(stderr,"failed feedback mode=%u\n",mode);
            return 7;
        }
    }
    for (unsigned bits : {16u,32u}) @autoreleasepool {
        if (!feedback(d,lib,0,csv,bits)) {
            std::fprintf(stderr,"failed indexed%u\n",bits);
            return 10;
        }
    }
    if (auto status=runPrivateChecks(d,lib,csv)) return status;
    for (auto f : {MTLPixelFormatRGBA8Unorm_sRGB,MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA16Float}) @autoreleasepool {
        if (!colorTarget(d,lib,f,csv)) {
            std::fprintf(stderr,"failed color format %lu\n",(unsigned long)f);
            return 11;
        }
    }
    if (auto status=runTileChecks(d,lib,csv)) return status;
    for (auto test:{slots::Sparse,slots::Full,slots::Lookup,slots::FetchMRT,slots::Face,slots::UInt16,slots::UInt32}) @autoreleasepool {
        if (!slotCheck(d,lib,test,csv)) return 13;
    }
    if (auto status=runMipChecks(d,lib,csv)) return status;
    if (quartzcore) @autoreleasepool {
        auto stock=[d newLibraryWithURL:[NSURL fileURLWithPath:quartzcore] error:&error];
        if (!stock || error) return 4;
        for (NSString *precision in @[@"lpf",@"lph"]) @autoreleasepool {
            if (!pathRect(d,stock,precision,csv)) return 16;
        }
        for (bool offset : {false,true}) @autoreleasepool {
            if (!filterCopy(d,stock,offset,csv)) return 17;
        }
        for (bool vertical : {false,true}) @autoreleasepool {
            if (!filterCopy(d,stock,vertical,csv,vertical?27:5)) return 18;
        }
        for (bool agx : {false,true}) @autoreleasepool {
            if (!filterMip(d,stock,agx,csv)) return 19;
        }
    }
#ifndef XMETAL_APPLE_REFERENCE
    @autoreleasepool { if (!runBinning(d,lib,csv)) return 8; }
#endif
    return frames ? runFrameLoop(d,lib,frames) : 0;
}

#ifdef XMETAL_APPLE_REFERENCE
int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc<2 || argc>4) return 2;
        FILE *frames=argc==4 ? std::fopen(argv[3],"w") : nullptr;
        if (argc==4 && !frames) return 10;
        int rc=runRenderChecks([NSString stringWithUTF8String:argv[1]],stdout,
                               argc>=3 ? [NSString stringWithUTF8String:argv[2]] : nil,frames);
        return frames && std::fclose(frames) ? 10 : rc;
    }
}
#endif
