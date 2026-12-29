// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#define VERIFY(cond) do{if(!(cond)){NSLog(@"failed at %d %@",__LINE__,err);std::abort();}}while(false)
int main(int argc,const char **argv) {
    @autoreleasepool {
        NSError *err=nil;
        auto dev=MTLCreateSystemDefaultDevice();
        VERIFY(argc==2 && [dev supportsFunctionPointers]);
        auto library=[dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
        VERIFY(library);
        auto fn=[library newFunctionWithName:@"invokeRuntime"];
        auto inc=[library newFunctionWithName:@"incrementValue"];
        auto scale=[library newFunctionWithName:@"scaleValue"];
        auto d=[MTLComputePipelineDescriptor new];
        d.computeFunction=fn;
        auto links=[MTLLinkedFunctions new];
        links.functions=@[inc,scale];
        d.linkedFunctions=links;
        auto p=[dev newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:&err];
        VERIFY(p);
        auto vt=[MTLVisibleFunctionTableDescriptor new];vt.functionCount=2;
        auto table=[p newVisibleFunctionTableWithDescriptor:vt];
        auto plus=[p functionHandleWithFunction:inc],mul=[p functionHandleWithFunction:scale];
        VERIFY(plus && mul && table);
        auto input=[dev newBufferWithLength:258*4 options:MTLResourceStorageModeShared];
        auto result=[dev newBufferWithLength:258*4 options:MTLResourceStorageModeShared];
        auto x=(float *)input.contents,y=(float *)result.contents;
        auto queue=[dev newCommandQueue];
        for (int i=0;i<258;i++) x[i]=float(i-93);
        for (int n=0;n<2;n++) {
            for (int i=0;i<258;i++) y[i]=-999;
            auto cb=[queue commandBuffer];
            auto enc=[cb computeCommandEncoder];
            [enc setComputePipelineState:p];
            [enc setBuffer:input offset:0 atIndex:0];
            [enc setBuffer:result offset:0 atIndex:1];
            [enc setVisibleFunctionTable:table atBufferIndex:2];
            [enc dispatchThreads:MTLSizeMake(257,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            [enc endEncoding];
            [table setFunction:n?mul:plus atIndex:0];
            [table setFunction:n?plus:mul atIndex:1];
            [cb commit];[cb waitUntilCompleted];
            VERIFY(cb.status==MTLCommandBufferStatusCompleted);
            for (int i=0;i<257;i++) VERIFY(y[i]==(((i+n)&1)?4*x[i]:x[i]+1));
            VERIFY(y[257]==-999);
        }
        std::printf("PASS %s visible table, 514 values, two late bindings, two guards\n",dev.name.UTF8String);
        auto compiler=[dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        VERIFY(compiler && [dev supportsFunctionPointersFromRender]);
        auto entry=[&](NSString *name) {
            auto desc=[MTL4LibraryFunctionDescriptor new];
            desc.library=library;
            desc.name=name;
            return desc;
        };
        auto binary=[&](NSString *name) {
            auto desc=[MTL4BinaryFunctionDescriptor new];
            desc.name=name;
            desc.functionDescriptor=entry(name);
            return [compiler newBinaryFunctionWithDescriptor:desc compilerTaskOptions:nil error:&err];
        };
        auto a=binary(@"incrementValue"),b=binary(@"scaleValue");
        VERIFY(a && b);
        auto desc=[MTL4RenderPipelineDescriptor new];
        desc.vertexFunctionDescriptor=entry(@"vertexRuntime");
        desc.fragmentFunctionDescriptor=entry(@"pixelRuntime");
        desc.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        desc.supportVertexBinaryLinking=YES;
        desc.supportFragmentBinaryLinking=YES;
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<2;++i) {
            vd.attributes[i].format=MTLVertexFormatFloat4;
            vd.attributes[i].offset=16*i;
            vd.attributes[i].bufferIndex=0;
        }
        vd.layouts[0].stride=32;
        desc.vertexDescriptor=vd;
        auto seed=[MTL4RenderPipelineDynamicLinkingDescriptor new];
        seed.vertexLinkingDescriptor.binaryLinkedFunctions=@[a];
        seed.fragmentLinkingDescriptor.binaryLinkedFunctions=@[b];
        auto parent=[compiler newRenderPipelineStateWithDescriptor:desc dynamicLinkingDescriptor:seed
                                         compilerTaskOptions:nil error:&err];
        VERIFY(parent);
        auto more=[MTL4RenderPipelineBinaryFunctionsDescriptor new];
        more.vertexAdditionalBinaryFunctions=@[b];
        more.fragmentAdditionalBinaryFunctions=@[a];
        auto draw=[parent newRenderPipelineStateWithBinaryFunctions:more error:&err];
        VERIFY(draw);
        auto vs=[draw newVisibleFunctionTableWithDescriptor:vt stage:MTLRenderStageVertex];
        auto fs=[draw newVisibleFunctionTableWithDescriptor:vt stage:MTLRenderStageFragment];
        VERIFY(vs && fs);
        auto texture=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                  width:8 height:4 mipmapped:NO];
        texture.storageMode=MTLStorageModeShared;
        texture.usage=MTLTextureUsageRenderTarget;
        auto target=[dev newTextureWithDescriptor:texture];
        VERIFY(target);
        auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=target;
        pass.colorAttachments[0].loadAction=MTLLoadActionClear;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        for (unsigned n=0;n<2;++n) {
            const float vertices[3][8]={{-1,-1,0,1,0,.5f,0,0},{3,-1,0,1,0,.5f,0,0},{-1,3,0,1,0,.5f,0,0}};
            auto cb=[queue commandBuffer];
            auto r=[cb renderCommandEncoderWithDescriptor:pass];
            [r setRenderPipelineState:draw];
            [r setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
            [r setVertexVisibleFunctionTable:vs atBufferIndex:2];
            [r setFragmentVisibleFunctionTable:fs atBufferIndex:2];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            for (unsigned i=0;i<2;++i) {
                auto v=[draw functionHandleWithBinaryFunction:(i^n) ? b : a stage:MTLRenderStageVertex];
                auto f=[draw functionHandleWithBinaryFunction:(i^n) ? a : b stage:MTLRenderStageFragment];
                VERIFY(v && f);
                [vs setFunction:v atIndex:i];
                [fs setFunction:f atIndex:i];
            }
            [cb commit];
            [cb waitUntilCompleted];
            VERIFY(cb.status==MTLCommandBufferStatusCompleted);
            uint8_t out[32][4]={};
            [target getBytes:out bytesPerRow:32 fromRegion:MTLRegionMake2D(0,0,8,4) mipmapLevel:0];
            for (unsigned i=0;i<32;++i) {
                VERIFY(out[i][0]==(n ? 128 : 96) && out[i][1]==(((i&1)^n) ? 96 : 128));
                VERIFY(!out[i][2] && out[i][3]==255);
            }
        }
        std::puts("PASS Apple GPU vertex and fragment binary append, two independent late table swaps, 64 RGBA8 pixels");
    }
}
