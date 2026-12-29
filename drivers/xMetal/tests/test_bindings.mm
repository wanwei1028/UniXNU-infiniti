// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#if defined(XMETAL_APPLE_REFERENCE)
using Compute=id<MTLComputePipelineState>;
#define CHECK(c) do { if (!(c)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#c); std::abort(); } } while (0)
#else
#import "../xMetalRender.h"
#import "../xMetalTile.h"
#import "../xMetal4.h"
#include "HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Compute=xMetalComputePipelineState *;
@interface xMetalDevice (BindingTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

using Bindings=NSArray<id<MTLBinding>> *;
static id<MTLBinding> find(Bindings bindings,NSString *name)
{
    for (id<MTLBinding> b in bindings) if ([b.name isEqualToString:name]) {
        CHECK(b.isUsed && b.isArgument && [b conformsToProtocol:@protocol(MTLBinding)]);
        return b;
    }
    NSLog(@"Missing %@ in %@",name,bindings);
    std::abort();
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
#if !defined(XMETAL_APPLE_REFERENCE)
    Events events;
#endif
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto d=MTLCreateSystemDefaultDevice();
#else
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
#endif
        NSError *error=nil;
        auto load=[&](NSString *file) {
            auto bytes=[NSData dataWithContentsOfFile:[@(argv[1]) stringByAppendingPathComponent:file]];
            CHECK(bytes.length);
            auto data=dispatch_data_create(bytes.bytes,bytes.length,nil,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            auto lib=[d newLibraryWithData:data error:&error];
            CHECK(lib && !error);
            return lib;
        };
        auto matrix=load(@"matrix.metallib"),checks=load(@"render-checks.metallib");
        const auto options=MTLPipelineOptionBindingInfo|MTLPipelineOptionBufferTypeInfo;
        auto increment=[matrix newFunctionWithName:@"increment"];
        MTLComputePipelineReflection *cr=nil;
        auto compute=[d newComputePipelineStateWithFunction:increment options:options reflection:&cr error:&error];
        CHECK(compute && !error && !compute.reflection && cr.bindings.count==2);
        auto input=(id<MTLBufferBinding>)find(cr.bindings,@"src");
        CHECK(input.type==MTLBindingTypeBuffer && input.index==0 && input.access==MTLBindingAccessReadOnly);
        CHECK(input.bufferAlignment==4 && input.bufferDataSize==4 && input.bufferDataType==MTLDataTypeUInt);
        CHECK(input.bufferPointerType.elementType==MTLDataTypeUInt && !input.bufferPointerType.elementIsArgumentBuffer);
        CHECK(find(cr.bindings,@"dst").access==MTLBindingAccessReadWrite);
        auto descriptor=[MTLComputePipelineDescriptor new];
        descriptor.computeFunction=(id)[matrix newFunctionWithName:@"copyPixels"];
        auto ready=dispatch_semaphore_create(0);
        [d newComputePipelineStateWithDescriptor:descriptor options:options
            completionHandler:^(Compute state,MTLComputePipelineReflection *info,NSError *e) {
                CHECK(state && !e && info.bindings.count==2);
                auto texture=(id<MTLTextureBinding>)find(info.bindings,@"dst");
                CHECK(texture.type==MTLBindingTypeTexture && texture.index==1 && texture.access==MTLBindingAccessWriteOnly);
                CHECK(texture.textureType==MTLTextureType2D && texture.textureDataType==MTLDataTypeFloat &&
                      !texture.isDepthTexture && texture.arrayLength==1);
                dispatch_semaphore_signal(ready);
            }];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
#if defined(XMETAL_APPLE_REFERENCE)
        CHECK([d newComputePipelineStateWithFunction:[checks newFunctionWithName:@"airShared"]
            options:options reflection:&cr error:&error] && !error);
        Bindings bindings=cr.bindings;
#else
        Bindings bindings=[checks reflectionForFunctionWithName:@"airShared"].bindings;
        CHECK(![checks reflectionForFunctionWithName:@"missing"]);
        auto sample=[checks reflectionForFunctionWithName:@"airSample"];
        auto filter=find(sample.bindings,@"filtering");
        CHECK(filter.type==MTLBindingTypeSampler && filter.index==3);
        auto bounds=(id<MTLBufferBinding>)find([checks reflectionForFunctionWithName:@"movedSlots"].bindings,@"q");
        CHECK(bounds.bufferDataType==MTLDataTypeStruct && bounds.bufferDataSize==16 &&
              bounds.bufferAlignment==8 && [bounds.bufferStructType memberByName:@"edge"].offset==8);
#endif
        auto scratch=(id<MTLThreadgroupBinding>)find(bindings,@"scratch");
        CHECK(scratch.index==3 && scratch.type==MTLBindingTypeThreadgroupMemory &&
              scratch.threadgroupMemoryAlignment==4 && scratch.threadgroupMemoryDataSize==4 &&
              scratch.access==MTLBindingAccessReadWrite);
        MTLRenderPipelineReflection *rr=nil;
#if defined(XMETAL_APPLE_REFERENCE)
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
#else
        auto pd=[xMetalRenderPipelineDescriptor new];
        pd.colorPixelFormat=MTLPixelFormatRGBA8Unorm;
#endif
        pd.vertexFunction=[matrix newFunctionWithName:@"passVertex"];
        pd.fragmentFunction=[matrix newFunctionWithName:@"passFragment"];
        pd.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<2;++i) {
            pd.vertexDescriptor.attributes[i].format=MTLVertexFormatFloat4;
            pd.vertexDescriptor.attributes[i].offset=16*i;
        }
        pd.vertexDescriptor.layouts[0].stride=32;
        auto plain=[d newRenderPipelineStateWithDescriptor:pd options:options reflection:&rr error:&error];
        CHECK(plain && !error && rr && !rr.fragmentBindings.count);
        CHECK(![(id<MTLRenderPipelineState>)plain reflection]);
        auto mesh=load(@"mesh.metallib");
        auto values=[MTLFunctionConstantValues new];
        bool green=true;
        [values setConstantValue:&green type:MTLDataTypeBool atIndex:3];
        auto md=[MTLMeshRenderPipelineDescriptor new];
        md.objectFunction=(id)[mesh newFunctionWithName:@"makeGrid" constantValues:values error:&error];
        md.meshFunction=(id)[mesh newFunctionWithName:@"makeTriangle"];
        md.fragmentFunction=(id)[mesh newFunctionWithName:@"meshColor"];
        md.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        auto render=[(id<MTLDevice>)d newRenderPipelineStateWithMeshDescriptor:md options:options reflection:&rr error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(render && !error && rr);
        for (Bindings stage in @[rr.objectBindings,rr.meshBindings]) {
            auto payload=(id<MTLObjectPayloadBinding>)find(stage,@"p");
            CHECK(payload.index==UINT32_MAX && payload.type==MTLBindingTypeObjectPayload &&
                  payload.access==(stage==rr.objectBindings?MTLBindingAccessReadWrite:MTLBindingAccessReadOnly) &&
                  payload.objectPayloadAlignment==16 &&
                  payload.objectPayloadDataSize==16);
        }
#if defined(XMETAL_APPLE_REFERENCE)
        auto td=[MTLTileRenderPipelineDescriptor new];
        td.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        td.tileFunction=[checks newFunctionWithName:@"gatherPixels"];
        auto tile=[d newRenderPipelineStateWithTileDescriptor:td options:options reflection:&rr error:&error];
#else
        auto compiler=[d newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        auto td=[MTL4TileRenderPipelineDescriptor new];
        auto tileFunction=[MTL4LibraryFunctionDescriptor new];
        tileFunction.library=(id)checks;
        tileFunction.name=@"gatherPixels";
        td.options=[MTL4PipelineOptions new];
        td.options.shaderReflection=MTL4ShaderReflectionBindingInfo|MTL4ShaderReflectionBufferTypeInfo;
        td.tileFunctionDescriptor=tileFunction;
        td.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto tile=[compiler newRenderPipelineStateWithDescriptor:td compilerTaskOptions:nil error:&error];
        rr=tile.reflection;
#endif
        if (error) NSLog(@"%@",error);
        CHECK(tile && !error && rr.tileBindings.count==4);
        CHECK(find(rr.tileBindings,@"tile").type==MTLBindingTypeImageblock);
        auto target=(id<MTLTextureBinding>)find(rr.tileBindings,@"out");
        CHECK(target.textureDataType==MTLDataTypeHalf && target.index==2 && target.access==MTLBindingAccessWriteOnly);
        auto gain=(id<MTLBufferBinding>)find(rr.tileBindings,@"gain");
        CHECK(gain.bufferDataSize==2 && gain.index==1 && gain.bufferDataType==MTLDataTypeHalf);
        puts("PASS compute, texture, threadgroup, render, object/mesh and tile binding reflection");
    }
}
