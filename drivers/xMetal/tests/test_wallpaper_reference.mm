// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "WallpaperPixels.hpp"
using namespace wallpaper;

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
        auto device=MTLCreateSystemDefaultDevice();
        auto queue=[device newCommandQueue];
        if (!queue) return 3;
        auto load=[&](NSString *path) {
            NSError *error=nil;
            auto url=[NSURL fileURLWithPath:[@(argv[1]) stringByAppendingPathComponent:path]];
            auto library=[device newLibraryWithURL:url error:&error];
            if (error) NSLog(@"%@ %@",path,error);
            return library;
        };
        auto dynamic=load(@"ExtensionKit/Extensions/DynamicBackgroundPosterExtension.appex/default.metallib");
        auto vfx=load(@"PrivateFrameworks/VFX.framework/default.metallib");
        auto mercury=load(@"ExtensionKit/Extensions/MercuryPosterExtension.appex/default.metallib");
        auto vertex=[vfx newFunctionWithName:@"vfx_draw_fullscreen_triangle_vertex"];
        if (!vertex || !dynamic || !mercury) return 4;
        Pixels previous;
        for (const auto &p:probes) for (unsigned frame=0;frame<2;++frame) @autoreleasepool {
            const auto fixture=frame ? nextFrame(p) : p;
            const bool post=p.effect==Effect::Mercury;
            auto pipeline=[MTLRenderPipelineDescriptor new];
            pipeline.vertexFunction=post ? [mercury newFunctionWithName:@"postVertex"] : vertex;
            pipeline.fragmentFunction=[(post?mercury:dynamic) newFunctionWithName:@(fixture.name)];
            if (!pipeline.vertexFunction || !pipeline.fragmentFunction) return 5;
            pipeline.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
            NSError *error=nil;
            auto state=[device newRenderPipelineStateWithDescriptor:pipeline error:&error];
            if (!state) { NSLog(@"%@",error); return 6; }
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                       width:width height:height mipmapped:NO];
            desc.storageMode=MTLStorageModeShared;
            desc.usage=MTLTextureUsageRenderTarget;
            auto color=[device newTextureWithDescriptor:desc];
            if (!color) return 7;
            fill(color,untouched);
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=color;
            pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            auto cmd=[queue commandBuffer];
            auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
            if (!enc) return 8;
            [enc setRenderPipelineState:state];
            if (post) {
                auto [image,lut]=mercuryInputs(device,frame);
                if (!image || !lut) return 12;
                [enc setFragmentTexture:image atIndex:0];
                [enc setFragmentTexture:lut atIndex:1];
            } else for (unsigned i=0;i<10;++i)
                [enc setFragmentBytes:fixture.uniforms[i] length:sizeof(fixture.uniforms[i]) atIndex:i];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:post?6:3];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) { NSLog(@"%@",cmd.error); return 9; }
            auto pixels=read(color);
            printf("%s %s frame=%u",device.name.UTF8String,fixture.name,frame);
            if (summary(pixels)!=count || !matches(pixels,fixture,frame))
                return 10;
            if (frame) {
                unsigned n=changedPixels(previous,pixels);
                printf("delta=%u/%u\n",n,count);
                if (!n) return 11;
            } else previous=std::move(pixels);
        }
    }
}
