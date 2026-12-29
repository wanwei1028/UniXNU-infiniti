// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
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
constexpr unsigned w=256, h=128;
constexpr auto rgba=MTLPixelFormatRGBA8Unorm, bgra=MTLPixelFormatBGRA8Unorm;
struct Vertex { float position[4], uv[2], tint[4]; };

bool sample(Device d, Library lib, FILE *csv, bool blue, uint64_t &fence)
{
    const char *name = blue ? "private-bgra8" : "private-rgba8";
    const auto format = blue ? bgra : rgba;
    auto pipeline = [&](bool consumer) {
        auto p = [MTLRenderPipelineDescriptor new];
        p.colorAttachments[0].pixelFormat = consumer ? rgba : format;
        if (consumer) {
            p.colorAttachments[1].pixelFormat=bgra;
            auto layout = [MTLVertexDescriptor vertexDescriptor];
            layout.attributes[0].format=layout.attributes[3].format=MTLVertexFormatFloat4;
            layout.attributes[1].format=MTLVertexFormatFloat2;
            layout.attributes[1].offset=offsetof(Vertex,uv);
            layout.attributes[3].offset=offsetof(Vertex,tint);
            layout.layouts[0].stride=sizeof(Vertex);
            p.vertexDescriptor=layout;
        }
        auto v = [lib newFunctionWithName:consumer ? @"panelDirect" : @"airQuad"];
        auto f = [lib newFunctionWithName:consumer ? @"border32" : @"airQuadDepth"];
        NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
        p.vertexFunction=v;
        p.fragmentFunction=f;
        auto state = [d newRenderPipelineStateWithDescriptor:p error:&error];
#else
        auto state = [d newRenderPipelineStateWithDescriptor:p vertexFunction:v fragmentFunction:f error:&error];
#endif
        if (!state) std::fprintf(stderr,"%s pipeline %d %s\n",name,consumer,error.description.UTF8String ?: "");
        return state;
    };
    auto write=pipeline(false), read=pipeline(true);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModePrivate;
    td.allowGPUOptimizedContents=YES;
    td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
    auto image=[d newTextureWithDescriptor:td];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    td.pixelFormat=rgba;
    auto first=[d newTextureWithDescriptor:td];
    td.pixelFormat=bgra;
    auto second=[d newTextureWithDescriptor:td];
    auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto cmd=[[d newCommandQueue] commandBuffer];
    if (!write || !read || !image || !first || !second || !sampler || !cmd) return false;
#ifdef XMETAL_APPLE_REFERENCE
    auto a=[MTLRenderPassDescriptor renderPassDescriptor], b=[MTLRenderPassDescriptor renderPassDescriptor];
    a.colorAttachments[0].texture=image;
    a.colorAttachments[0].loadAction=MTLLoadActionClear;
    a.colorAttachments[0].storeAction=MTLStoreActionStore;
    b.colorAttachments[0].texture=first;
    b.colorAttachments[1].texture=second;
    for (unsigned i=0; i<2; ++i) {
        b.colorAttachments[i].loadAction=MTLLoadActionClear;
        b.colorAttachments[i].storeAction=MTLStoreActionStore;
    }
#else
    auto a=[xMetalRenderPassDescriptor new], b=[xMetalRenderPassDescriptor new];
    a.colorTexture=image;
    a.executionMode=xMetalRenderModeGmemCompressed;
    b.colorTexture=first;
    b.secondaryColorTexture=second;
    a.loadAction=b.loadAction=b.secondaryLoadAction=MTLLoadActionClear;
    a.storeAction=b.storeAction=b.secondaryStoreAction=MTLStoreActionStore;
#endif
    auto producer=[cmd renderCommandEncoderWithDescriptor:a];
    if (!producer) return false;
    alignas(16) const float clip[]={2,2,-1,-1};
    [producer setRenderPipelineState:write];
    [producer setVertexBytes:clip length:sizeof(clip) atIndex:5];
    [producer drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [producer endEncoding];
    auto consumer=[cmd renderCommandEncoderWithDescriptor:b];
    if (!consumer) return false;
    constexpr Vertex quad[]={
        {{-1, 1,0,1},{0,0},{1,1,1,1}}, {{-1,-1,0,1},{0,1},{1,1,1,1}},
        {{ 1, 1,0,1},{1,0},{1,1,1,1}}, {{ 1,-1,0,1},{1,1},{1,1,1,1}},
    };
    alignas(16) const float matrix[]={1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
    alignas(16) const float bounds[]={0,1,0,0, 1,0,1,1};
    [consumer setRenderPipelineState:read];
    [consumer setVertexBytes:quad length:sizeof(quad) atIndex:0];
    [consumer setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
    [consumer setFragmentTexture:image atIndex:3];
    [consumer setFragmentSamplerState:sampler atIndex:0];
    [consumer setFragmentBytes:bounds length:sizeof(bounds) atIndex:1];
    [consumer drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [consumer endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submitted=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.error || cmd.status!=MTLCommandBufferStatusCompleted) {
        std::fprintf(stderr,"%s completion %lu %s\n",name,(unsigned long)cmd.status,cmd.error.description.UTF8String ?: "");
        return false;
    }
#ifndef XMETAL_APPLE_REFERENCE
    if (!cmd.submittedFence || fence==cmd.submittedFence) return false;
    fence=cmd.submittedFence;
#endif
    constexpr size_t guard=256, stride=w*4+64;
    for (unsigned out=0; out<2; ++out) {
        std::vector<uint8_t> bytes(stride*h+2*guard,0x69);
        [out ? second : first getBytes:bytes.data()+guard bytesPerRow:stride
                            fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
        for (size_t i=0; i<bytes.size(); ++i) {
            const auto x=(i-guard)%stride, y=(i-guard)/stride;
            unsigned want=0x69;
            if (x<4*w && y<h) {
                const unsigned r=((2*(x/4)+1)*255+w)/(2*w);
                const unsigned g=((2*(h-1-y)+1)*255+h)/(2*h);
                const unsigned color[]={r,g,0,255};
                want=color[out && !(x&1) ? 2-(x%4) : x%4];
            }
            if (bytes[i]!=want) {
                std::fprintf(stderr,"%s fence=%llu target=%u byte=%zu got=%u expected=%u\n",
                             name,fence,out,i,bytes[i],want);
                return false;
            }
        }
    }
    return std::fprintf(csv,"%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",name,w,h,w*h*2,
                        submitted-start,done-submitted,fence)>0 && !std::fflush(csv);
}
}

bool depthUbwcChecks(Device d, Library lib, FILE *csv, uint64_t &fence)
{
    auto q = [d newCommandQueue];
    if (!q) return false;
    auto makeColor = [&](MTLPixelFormat fmt) {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        return [d newTextureWithDescriptor:td];
    };
    auto makePipe = [&](MTLPixelFormat depthFmt, MTLPixelFormat stencilFmt) {
        auto p = [MTLRenderPipelineDescriptor new];
        p.colorAttachments[0].pixelFormat = rgba;
        p.depthAttachmentPixelFormat = depthFmt;
        p.stencilAttachmentPixelFormat = stencilFmt;
        auto layout = [MTLVertexDescriptor vertexDescriptor];
        layout.attributes[0].format = layout.attributes[3].format = MTLVertexFormatFloat4;
        layout.attributes[1].format = MTLVertexFormatFloat2;
        layout.attributes[1].offset = offsetof(Vertex, uv);
        layout.attributes[3].offset = offsetof(Vertex, tint);
        layout.layouts[0].stride = sizeof(Vertex);
        p.vertexDescriptor = layout;
        auto v = [lib newFunctionWithName:@"panelDirect"];
        auto f = [lib newFunctionWithName:@"border32"];
        NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
        p.vertexFunction = v;
        p.fragmentFunction = f;
        return [d newRenderPipelineStateWithDescriptor:p error:&error];
#else
        return [d newRenderPipelineStateWithDescriptor:p vertexFunction:v fragmentFunction:f error:&error];
#endif
    };
    auto sampler = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto srcTexDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rgba width:w height:h mipmapped:NO];
    srcTexDesc.storageMode = MTLStorageModeShared;
    srcTexDesc.usage = MTLTextureUsageShaderRead;
    auto srcTex = [d newTextureWithDescriptor:srcTexDesc];
    std::vector<uint8_t> white(w * h * 4, 0xff);
    [srcTex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:white.data() bytesPerRow:w * 4];
    constexpr Vertex quad[] = {
        {{-1, 1, 0, 1}, {0, 0}, {1, 1, 1, 1}}, {{-1, -1, 0, 1}, {0, 1}, {1, 1, 1, 1}},
        {{ 1, 1, 0, 1}, {1, 0}, {1, 1, 1, 1}}, {{ 1, -1, 0, 1}, {1, 1}, {1, 1, 1, 1}},
    };
    alignas(16) const float matrix[] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
    alignas(16) const float bounds[] = {0,1,0,0, 1,0,1,1};
    auto runDepthPass = [&](id color, id depth, id stencil,
                            id pso, MTLLoadAction dLoad, MTLStoreAction dStore,
                            MTLLoadAction sLoad, MTLStoreAction sStore, double clearD, uint32_t clearS,
                            MTLCompareFunction dCmp, bool dWrite, MTLCompareFunction sCmp, uint32_t sRef) {
        auto cmd = [q commandBuffer];
        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        if (depth) {
            rp.depthAttachment.texture = depth;
            rp.depthAttachment.loadAction = dLoad;
            rp.depthAttachment.storeAction = dStore;
            rp.depthAttachment.clearDepth = clearD;
        }
        if (stencil) {
            rp.stencilAttachment.texture = stencil;
            rp.stencilAttachment.loadAction = sLoad;
            rp.stencilAttachment.storeAction = sStore;
            rp.stencilAttachment.clearStencil = clearS;
        }
        auto enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return false;
        if (pso) {
            auto dsd = [MTLDepthStencilDescriptor new];
            dsd.depthCompareFunction = dCmp;
            dsd.depthWriteEnabled = dWrite;
            if (stencil) {
                dsd.frontFaceStencil.stencilCompareFunction = sCmp;
                dsd.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
                dsd.backFaceStencil.stencilCompareFunction = sCmp;
                dsd.backFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
            }
            [enc setRenderPipelineState:pso];
            [enc setDepthStencilState:[d newDepthStencilStateWithDescriptor:dsd]];
            if (stencil) [enc setStencilReferenceValue:sRef];
            [enc setVertexBytes:quad length:sizeof(quad) atIndex:0];
            [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
            [enc setFragmentTexture:srcTex atIndex:3];
            [enc setFragmentSamplerState:sampler atIndex:0];
            [enc setFragmentBytes:bounds length:sizeof(bounds) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error || cmd.status != MTLCommandBufferStatusCompleted) return false;
#ifndef XMETAL_APPLE_REFERENCE
        if (!cmd.submittedFence || fence == cmd.submittedFence) return false;
        fence = cmd.submittedFence;
#endif
        return true;
    };
    auto checkColor = [&](id tex, bool expectHit) {
        std::vector<uint8_t> px(w * h * 4, 0x55);
        [tex getBytes:px.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        const unsigned mid = (h / 2 * w + w / 2) * 4;
        return expectHit ? (px[mid + 3] == 255) : (px[mid + 3] == 0);
    };

    for (unsigned round = 0; round < 2; ++round)
    for (auto fmt : {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm, MTLPixelFormatDepth32Float_Stencil8}) @autoreleasepool {
        const bool hasS = fmt == MTLPixelFormatDepth32Float_Stencil8;
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.allowGPUOptimizedContents = YES;
        td.usage = MTLTextureUsageRenderTarget;
        auto zs = [d newTextureWithDescriptor:td];
        auto c1 = makeColor(rgba), c2 = makeColor(rgba), c3 = makeColor(rgba);
        auto pso = makePipe(fmt, hasS ? fmt : MTLPixelFormatInvalid);
        if (!zs || !c1 || !c2 || !c3 || !pso) return false;
        const auto start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        // Clear depth=0.75 (+ stencil=0x5a), store, then reload & draw at z=0.0 (passes Less, writes 0.0).
        if (!runDepthPass(c1, zs, hasS ? zs : nil, nil, MTLLoadActionClear, MTLStoreActionStore,
                          MTLLoadActionClear, MTLStoreActionStore, 0.75, 0x5a,
                          MTLCompareFunctionAlways, NO, MTLCompareFunctionAlways, 0x5a)) return false;
        if (!runDepthPass(c2, zs, hasS ? zs : nil, pso, MTLLoadActionLoad, MTLStoreActionStore,
                          MTLLoadActionLoad, MTLStoreActionStore, 0.0, 0,
                          MTLCompareFunctionLess, YES, hasS ? MTLCompareFunctionEqual : MTLCompareFunctionAlways, 0x5a)) return false;
        if (!checkColor(c2, true)) return false;
        // Reload stored depth=0.0 -> Less must fail and leave c3 clear (alpha=0).
        if (!runDepthPass(c3, zs, hasS ? zs : nil, pso, MTLLoadActionLoad, MTLStoreActionStore,
                          MTLLoadActionLoad, MTLStoreActionStore, 0.0, 0,
                          MTLCompareFunctionLess, NO, MTLCompareFunctionAlways, 0x5a)) return false;
        if (!checkColor(c3, false)) return false;
        if (hasS && round == 0) {
            auto zsCopy = [d newTextureWithDescriptor:td];
            auto zBuf = [d newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
            auto sBuf = [d newBufferWithLength:w * h options:MTLResourceStorageModeShared];
            if (!zsCopy || !zBuf || !sBuf) return false;
            auto cmd = [q commandBuffer];
            auto blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:zs sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1) toBuffer:zBuf destinationOffset:0
           destinationBytesPerRow:w * 4 destinationBytesPerImage:w * h * 4 options:MTLBlitOptionDepthFromDepthStencil];
            [blit copyFromTexture:zs sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1) toBuffer:sBuf destinationOffset:0
           destinationBytesPerRow:w destinationBytesPerImage:w * h options:MTLBlitOptionStencilFromDepthStencil];
            [blit copyFromTexture:zs sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1) toTexture:zsCopy destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error || cmd.status != MTLCommandBufferStatusCompleted) return false;
            const auto *zVals = static_cast<const float *>(zBuf.contents);
            const auto *sVals = static_cast<const uint8_t *>(sBuf.contents);
            if (zVals[0] != 0.0f || sVals[0] != 0x5a) return false;
            std::vector<float> uploadZ(w * h, 0.5f);
            std::memcpy(zBuf.contents, uploadZ.data(), uploadZ.size() * sizeof(float));
            auto cmd2 = [q commandBuffer];
            auto blit2 = [cmd2 blitCommandEncoder];
            [blit2 copyFromBuffer:zBuf sourceOffset:0 sourceBytesPerRow:w * 4 sourceBytesPerImage:w * h * 4
                       sourceSize:MTLSizeMake(w, h, 1) toTexture:zsCopy destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0) options:MTLBlitOptionDepthFromDepthStencil];
            [blit2 endEncoding];
            [cmd2 commit];
            [cmd2 waitUntilCompleted];
            if (cmd2.error || cmd2.status != MTLCommandBufferStatusCompleted) return false;
            if (!runDepthPass(c1, zsCopy, zsCopy, pso, MTLLoadActionLoad, MTLStoreActionStore,
                              MTLLoadActionLoad, MTLStoreActionStore, 0.0, 0,
                              MTLCompareFunctionLess, NO, MTLCompareFunctionEqual, 0x5a)) return false;
            if (!checkColor(c1, true)) return false;
        }
        const auto done = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        const char *name = fmt == MTLPixelFormatDepth32Float ? (round ? "private-ubwc-d32f-reuse" : "private-ubwc-d32f") :
                           fmt == MTLPixelFormatDepth16Unorm ? (round ? "private-ubwc-d16-reuse" : "private-ubwc-d16") :
                           (round ? "private-ubwc-d32s8-reuse" : "private-ubwc-d32s8");
        if (std::fprintf(csv, "%s,1,%u,%u,%u,0,%llu,%llu,0,PASS\n", name, w, h, w * h, done - start, fence) <= 0 ||
            std::fflush(csv)) return false;
    }
    return true;
}

int runPrivateChecks(Device d, Library lib, FILE *csv)
{
    uint64_t fence=0;
    for (bool blue : {false,true}) @autoreleasepool {
        if (!sample(d,lib,csv,blue,fence)) {
            std::fprintf(stderr,"failed private %s\n",blue ? "BGRA8" : "RGBA8");
            return 9;
        }
    }
    if (!depthUbwcChecks(d, lib, csv, fence)) {
        std::fprintf(stderr, "failed private UBWC depth/stencil checks\n");
        return 10;
    }
    return 0;
}
