// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "SlotDraw.hpp"

namespace slots {
constexpr unsigned pathSize=256;
struct PathResult : Result { Texture secondary=nil; };

inline bool pathBlit(Device d, Library lib, NSString *precision, Texture coverage, PathResult &result)
{
    auto v=[lib newFunctionWithName:[@"path_blit_vert_" stringByAppendingString:precision]];
    auto f=[lib newFunctionWithName:[@"path_blit_frag_" stringByAppendingString:precision]];
    if (!v || !f || !coverage) return false;
    auto pd=[MTLRenderPipelineDescriptor new];
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                    width:pathSize height:pathSize mipmapped:NO];
    desc.usage=MTLTextureUsageRenderTarget;
    desc.storageMode=MTLStorageModeShared;
    result.output=[d newTextureWithDescriptor:desc];
    result.secondary=[d newTextureWithDescriptor:desc];
    if (!result.output || !result.secondary) return false;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction=v;
    pd.fragmentFunction=f;
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
#else
    auto pass=[xMetalRenderPassDescriptor new];
#endif
    for (unsigned i=0;i<3;++i) {
        auto t=i==2 ? coverage : i==1 ? result.secondary : result.output;
        pd.colorAttachments[i].pixelFormat=t.pixelFormat;
        if (i==2) pd.colorAttachments[i].writeMask=MTLColorWriteMaskRed;
        auto load=i==2 ? MTLLoadActionLoad : MTLLoadActionClear;
#ifdef XMETAL_APPLE_REFERENCE
        auto a=pass.colorAttachments[i];
        a.texture=t;
        a.loadAction=load;
        a.storeAction=MTLStoreActionStore;
        a.clearColor=MTLClearColor{};
#else
        [pass setColorTexture:t resolveTexture:nil loadAction:load storeAction:MTLStoreActionStore
                   clearColor:MTLClearColor{} atIndex:i];
#endif
    }
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    auto state=[d newRenderPipelineStateWithDescriptor:pd error:&error];
#else
    auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr,"path_blit %s PSO %s\n",precision.UTF8String,error.description.UTF8String ?: "unavailable");
        return false;
    }
    struct alignas(8) Region { float rect[4]; uint16_t color[4]; };
    static_assert(sizeof(Region)==24);
    const Region regions[]={{{-.75f,.75f,0,-.75f},{0x3c00,0x3400,0x3800,0x3c00}},
                            {{0,.75f,.75f,-.75f},{0x3800,0,0x3c00,0x3400}}};
    alignas(16) const float mvp[]={1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1};
    const float gain=.5f;
    auto buffer=[d newBufferWithBytes:regions length:sizeof(regions) options:MTLResourceStorageModeShared];
    auto cmd=[[d newCommandQueue] commandBuffer];
    auto e=[cmd renderCommandEncoderWithDescriptor:pass];
    if (!e || !buffer) return false;
    [e setRenderPipelineState:state];
    [e setVertexBuffer:buffer offset:0 atIndex:1];
    [e setVertexBytes:mvp length:sizeof(mvp) atIndex:2];
    [e setFragmentBytes:&gain length:sizeof(gain) atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:2];
    [e endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"path_blit completion %s\n",cmd.error.description.UTF8String ?: "incomplete");
        return false;
    }
    result.commit=submit-start;
    result.wait=done-submit;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(result.fence=cmd.submittedFence)) return false;
#endif
    return true;
}
}
