// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <array>
#include <cstdio>
#include <time.h>
#include <vector>
#ifndef XMETAL_APPLE_REFERENCE
#import "xMetalRender.h"
#import "xMetalIOSurface.h"
#endif

namespace slots {
#ifdef XMETAL_APPLE_REFERENCE
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Texture = id<MTLTexture>;
#else
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Texture = xMetalTexture *;
#endif
constexpr unsigned width=256,height=128;
enum Test { Sparse, Full, Lookup, FetchMRT, Face, UInt16, UInt32 };
struct Result {
    Texture output=nil;
    uint64_t commit=0, wait=0, fence=0;
};

inline bool draw(Device d, Library lib, Test test, Result &result)
{
    const bool lookup=test==Lookup, mrt=test==FetchMRT, face=test==Face;
    const bool integer=test==UInt16 || test==UInt32;
    const unsigned last=lookup || face || integer ? 0 : mrt ? 2 : 7;
    auto v=[lib newFunctionWithName:test==Full ? @"airAttribute" : test==UInt32 ? @"airFullscreen" : @"airQuad"];
    auto f=[lib newFunctionWithName:integer ? @"airUIntPair" : face ? @"airFace" :
                                    lookup ? @"airLookup" : mrt ? @"airFetchMRT" : @"airSparse"];
    if (!v || !f) return false;
    auto pd=[MTLRenderPipelineDescriptor new];
    if (test==Full) {
        auto desc=[MTLVertexDescriptor vertexDescriptor];
        desc.attributes[3].format=MTLVertexFormatFloat2;
        desc.attributes[3].bufferIndex=7;
        desc.layouts[7].stride=2*sizeof(float);
        pd.vertexDescriptor=desc;
    }
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction=v;
    pd.fragmentFunction=f;
    auto p=[MTLRenderPassDescriptor renderPassDescriptor];
#else
    auto p=[xMetalRenderPassDescriptor new];
#endif
    for (unsigned i=0;i<=last;++i) {
        if (test==Sparse && i!=3 && i!=7) continue;
        const bool dest=i==(mrt ? 0 : last);
        const auto format=integer ? (test==UInt16 ? MTLPixelFormatRG16Uint : MTLPixelFormatRG32Uint) :
                          lookup || (mrt && i!=1) ? MTLPixelFormatRGBA16Float :
                          dest && !face ? MTLPixelFormatR32Float : MTLPixelFormatRG16Float;
        auto a=pd.colorAttachments[i];
        a.pixelFormat=format;
        if (!dest) a.writeMask=MTLColorWriteMaskNone;
        auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
        t.usage=MTLTextureUsageRenderTarget;
        t.storageMode=dest ? MTLStorageModeShared : MTLStorageModeMemoryless;
        auto texture=[d newTextureWithDescriptor:t];
        if (!texture) return false;
        if (dest) result.output=texture;
        auto store=dest ? MTLStoreActionStore : MTLStoreActionDontCare;
        constexpr MTLClearColor layers[]={{0,0,1,1},{.5,.25,0,0},{1,0,0,0}};
        auto clear=integer ? MTLClearColor{111,222,0,0} : mrt ? layers[i] : lookup ? MTLClearColor{0.25,0,1,0} :
                   i==3 ? MTLClearColor{-0.5,1.25,0,0} : MTLClearColor{-2.5,0,0,0};
#ifdef XMETAL_APPLE_REFERENCE
        auto c=p.colorAttachments[i];
        c.texture=texture;
        c.loadAction=MTLLoadActionClear;
        c.storeAction=store;
        c.clearColor=clear;
#else
        [p setColorTexture:texture resolveTexture:nil loadAction:MTLLoadActionClear storeAction:store
                clearColor:clear atIndex:i];
#endif
    }
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    auto state=[d newRenderPipelineStateWithDescriptor:pd error:&error];
#else
    auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr,"slot PSO %s\n",error.description.UTF8String ?: "unavailable");
        return false;
    }
    auto cmd=[[d newCommandQueue] commandBuffer];
    auto enc=[cmd renderCommandEncoderWithDescriptor:p];
    if (!enc) return false;
    [enc setRenderPipelineState:state];
    if (test==Full) {
        alignas(16) const float xy[]{-1,-1,3,-1,-1,3};
        [enc setVertexBytes:xy length:sizeof(xy) atIndex:7];
    } else if (test!=UInt32) {
        alignas(16) const float clip[]{2,2,-1,-1};
        [enc setVertexBytes:clip length:sizeof(clip) atIndex:5];
    }
    if (integer) {
        auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:result.output.pixelFormat
                                 width:width height:height mipmapped:NO];
        t.storageMode=MTLStorageModeShared;
        t.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:t];
        if (!source) return false;
        const auto n=test==UInt16 ? 1u : 2u;
        std::vector<uint32_t> data(n*width*height);
        for (unsigned i=0;i<width*height;++i) {
            if (n==1) data[i]=(i%width+5000)|((i/width+62000)<<16);
            else { data[i*2]=0x28123456+i%width; data[i*2+1]=0xb61234ff+i/width; }
        }
        [source replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:data.data() bytesPerRow:4*n*width];
        [enc setFragmentTexture:source atIndex:3];
    }
    if (lookup || mrt || integer) {
        auto t=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                  width:16 height:16 mipmapped:NO];
        t.storageMode=MTLStorageModeShared;
        t.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:t];
        auto sd=[MTLSamplerDescriptor new];
        auto sampler=[d newSamplerStateWithDescriptor:sd];
        if (!source || !sampler) return false;
        std::array<uint32_t,256> green;
        green.fill(0xff00ff00u);
        [source replaceRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0 withBytes:green.data() bytesPerRow:64];
        [enc setFragmentTexture:source atIndex:mrt || integer ? 4 : 9];
        if (!integer) [enc setFragmentSamplerState:sampler atIndex:2];
        if (mrt) {
            sd.sAddressMode=sd.tAddressMode=MTLSamplerAddressModeClampToZero;
            auto border=[d newSamplerStateWithDescriptor:sd];
            if (!border) return false;
            [enc setFragmentSamplerState:border atIndex:6];
        } else if (lookup) {
            std::array<uint16_t,8192+32> lut{};
            lut[32+(0x3400>>3)]=0xb800;
            auto table=[d newBufferWithBytes:lut.data() length:sizeof(lut) options:MTLResourceStorageModeShared];
            if (!table) return false;
            [enc setFragmentBuffer:table offset:64 atIndex:7];
        }
    }
    [enc setScissorRect:MTLScissorRect{0,0,width/2,height}];
    if (face) [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    if (face) {
        [enc setScissorRect:MTLScissorRect{width/2,0,width/2,height}];
        [enc setFrontFacingWinding:MTLWindingClockwise];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [enc endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"slot completion %s\n",cmd.error.description.UTF8String ?: "failed");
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
