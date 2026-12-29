// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include "xMetalAir.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (AppTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (AppTests)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

#include "TriangleDraws.hpp"

int main(int argc,char **argv)
{
    if (argc!=4) return 2;
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=64u<<20;
        trace->inspect=[](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(!(ib.bytes%4) && triangleDraws(host,ib.iova,ib.bytes/4)==1);
        };
        trace->allow(3);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&error];
        auto v=[lib newFunctionWithName:@(argv[2])], f=[lib newFunctionWithName:@(argv[3])];
        if (error) NSLog(@"%@",error);
        CHECK(v && f && !error);
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        for (MTLVertexAttribute *a in v.vertexAttributes) if (a.active) {
            CHECK(a.attributeType==MTLDataTypeFloat2 || a.attributeType==MTLDataTypeFloat4);
            if (!pd.vertexDescriptor) pd.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
            auto field=pd.vertexDescriptor.attributes[a.attributeIndex];
            field.format=a.attributeType==MTLDataTypeFloat2 ? MTLVertexFormatFloat2 : MTLVertexFormatFloat4;
            field.bufferIndex=a.attributeIndex;
            pd.vertexDescriptor.layouts[a.attributeIndex].stride=16;
        }
        auto state=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(state && !error && state.vertex->interpolated().buffers.empty());
        const auto &fs=state.fragment->interpolated();
        auto queue=[d newCommandQueue];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:128 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto source=[d newTextureWithDescriptor:td];
        auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        td.usage=MTLTextureUsageRenderTarget;
        alignas(16) const uint8_t data[4096]{};
        uint64_t last=0;
        for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed}) @autoreleasepool {
            td.storageMode=mode==xMetalRenderModeGmemCompressed ? MTLStorageModePrivate : MTLStorageModeShared;
            td.allowGPUOptimizedContents=td.storageMode==MTLStorageModePrivate;
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=[d newTextureWithDescriptor:td];
            pass.loadAction=MTLLoadActionLoad;
            pass.storeAction=MTLStoreActionStore;
            pass.executionMode=mode;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(pass.colorTexture && enc);
            [enc setRenderPipelineState:state];
            for (const auto &a:state.vertex->interpolated().attributes)
                [enc setVertexBytes:data length:48 atIndex:a.index];
            for (auto b:fs.buffers) {
                CHECK(b.bytes<=sizeof(data));
                [enc setFragmentBytes:data length:b.bytes atIndex:b.index];
            }
            for (unsigned i=0;i<fs.sampleCount();++i) {
                auto s=fs.sample(i);
                [enc setFragmentTexture:source atIndex:s.textureIndex];
                if (!s.inlineSampler.enabled) [enc setFragmentSamplerState:sampler atIndex:s.samplerIndex];
            }
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) NSLog(@"%@",cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence>last);
            last=cmd.submittedFence;
        }
        CHECK(trace->snapshot().submissions==3);
        std::printf("PASS host %s + %s, 3 paths, %u textures, %zu fragment buffers\n",
                    argv[2],argv[3],fs.sampleCount(),fs.buffers.size());
    }
}
