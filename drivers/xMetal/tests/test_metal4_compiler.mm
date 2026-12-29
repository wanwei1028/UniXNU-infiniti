// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../xMetal4.h"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../xMetalTile.h"
#include "HostChannel.hpp"
#include "A840Blend.hpp"
#include "xMetalAir.hpp"
#include "../NativePrograms.hpp"
#include "A840GeneralCompute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (CompilerTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (CompilerTest)
- (const xmetal::air::Shader *)program;
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t,3>)localSize
                           storageFormats:(const std::array<xmetal::air::TextureFormat,128> &)formats
                         threadgroupBytes:(const std::array<uint32_t,31> &)tg
                           nonUniformGrid:(BOOL)partial status:(IOReturn *)error;
@end
@interface xMetalRenderPipelineState (CompilerTest)
- (const xmetal::air::Shader *)fragment;
- (const xmetal::air::Shader *)vertex;
- (xmetal::a8xx::BlendState)blend;
@end
#endif

static MTL4LibraryFunctionDescriptor *entry(id<MTLLibrary> lib,NSString *name)
{
    auto f=[MTL4LibraryFunctionDescriptor new];
    f.library=lib;
    f.name=name;
    return f;
}

static void waitFor(id<MTL4CompilerTask> task,id<MTL4Compiler> compiler,dispatch_semaphore_t ready)
{
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(task && task.compiler==compiler);
#else
    (void)compiler;
#endif
    [task waitUntilCompleted];
    CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    if (task) CHECK(task.status==MTL4CompilerTaskStatusFinished);
#if !defined(XMETAL_APPLE_REFERENCE)
    [task waitUntilCompleted];
#endif
}

#if !defined(XMETAL_APPLE_REFERENCE)
static void archives(id<MTLDevice> device,id<MTLLibrary> matrix,id<MTLLibrary> render)
{
    using Library=xmetal::air::Library;
    NSError *error=nil;
    auto sd=[MTL4PipelineDataSetSerializerDescriptor new];
    auto descriptors=[device newPipelineDataSetSerializerWithDescriptor:sd];
    sd.configuration=MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    auto binaries=[device newPipelineDataSetSerializerWithDescriptor:sd];
    sd.configuration|=MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors;
    auto serializer=[device newPipelineDataSetSerializerWithDescriptor:sd];
    CHECK(descriptors && binaries && serializer);
    sd.configuration=MTL4PipelineDataSetSerializerConfiguration(4);
    CHECK(![device newPipelineDataSetSerializerWithDescriptor:sd]);
    auto dir=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                        isDirectory:YES];
    auto fm=NSFileManager.defaultManager;
    CHECK([fm createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:nil error:&error]);
    auto url=[dir URLByAppendingPathComponent:@"programs.bin"];
    auto emptyURL=[dir URLByAppendingPathComponent:@"empty.bin"];
    CHECK(![descriptors serializeAsArchiveAndFlushToURL:url error:&error] && error);
    CHECK(![binaries serializeAsPipelinesScriptWithError:&error] && error);
    auto compilerDesc=[MTL4CompilerDescriptor new];
    compilerDesc.pipelineDataSetSerializer=serializer;
    auto cd=[MTL4ComputePipelineDescriptor new];
    cd.computeFunctionDescriptor=entry(matrix,@"increment");
    cd.requiredThreadsPerThreadgroup=MTLSizeMake(64,1,1);
    cd.maxTotalThreadsPerThreadgroup=64;
    auto rd=[MTL4RenderPipelineDescriptor new];
    rd.vertexFunctionDescriptor=entry(render,@"airFullscreen");
    rd.fragmentFunctionDescriptor=entry(render,@"airQuadDepth");
    rd.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    auto bd=[MTL4BinaryFunctionDescriptor new];
    bd.name=@"airVisible";
    bd.functionDescriptor=entry(render,@"airVisible");
    auto count=[&](id<MTL4PipelineDataSetSerializer> s) {
        auto data=[s serializeAsPipelinesScriptWithError:&error];
        CHECK(data && !error);
        NSDictionary *script=[NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        CHECK(script && !error && [script[@"pipelines"] isKindOfClass:NSArray.class]);
        return [script[@"pipelines"] count];
    };
    NSData *code=nil;
    @autoreleasepool {
        auto capture=[device newCompilerWithDescriptor:compilerDesc error:&error];
        CHECK(capture && !error && capture.pipelineDataSetSerializer==serializer);
        auto c=[capture newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(c && !error);
        auto &binary=[(xMetalComputePipelineState *)c program]->binary();
        code=[NSData dataWithBytes:binary.code length:binary.code_bytes];
        CHECK(code.length);
        CHECK([capture newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error] && !error);
        auto r=[capture newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(r && !error);
        CHECK([capture newBinaryFunctionWithDescriptor:bd compilerTaskOptions:nil error:&error] && !error);
        CHECK([capture newBinaryFunctionWithDescriptor:bd compilerTaskOptions:nil error:&error] && !error);
        CHECK(count(serializer)==3);
        CHECK(![serializer serializeAsArchiveAndFlushToURL:dir error:&error] && error && count(serializer)==3);
        CHECK([serializer serializeAsArchiveAndFlushToURL:url error:&error] && !error && count(serializer)==0);
        CHECK([serializer serializeAsArchiveAndFlushToURL:emptyURL error:&error] && !error);
    }
    compilerDesc.pipelineDataSetSerializer=descriptors;
    auto scriptCompiler=[device newCompilerWithDescriptor:compilerDesc error:&error];
    auto visible=[scriptCompiler newBinaryFunctionWithDescriptor:bd compilerTaskOptions:nil error:&error];
    CHECK(visible && !error && visible.functionType==MTLFunctionTypeVisible && count(descriptors)==1);
    auto archive=[device newArchiveWithURL:url error:&error];
    CHECK(archive && !error);
    Events otherEvents;
    @autoreleasepool {
        std::shared_ptr<Session> otherSession;
        CHECK(!Session::open(std::make_unique<HostChannel>(otherEvents),otherSession));
        id<MTLDevice> other=(id)[[xMetalDevice alloc] initWithSession:otherSession];
        CHECK(![other newCompilerWithDescriptor:compilerDesc error:&error] && error);
        CHECK(![other functionHandleWithBinaryFunction:visible]);
        auto reopened=[other newArchiveWithURL:url error:&error];
        CHECK(reopened && !error && ![reopened newComputePipelineStateWithDescriptor:cd error:&error] && error);
        auto foreign=[MTL4CompilerTaskOptions new];
        foreign.lookupArchives=@[reopened];
        CHECK(![scriptCompiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:foreign error:&error] && error);
    }
    auto empty=[device newArchiveWithURL:emptyURL error:&error];
    CHECK(empty && !error);
    CHECK(![empty newComputePipelineStateWithDescriptor:cd error:&error] && error);
    CHECK(![empty newBinaryFunctionWithDescriptor:bd error:&error] && error);
    auto recovered=[archive newBinaryFunctionWithDescriptor:bd error:&error];
    CHECK(recovered && !error && [recovered.name isEqual:@"airVisible"] && recovered.functionType==MTLFunctionTypeVisible);
    CHECK([[device functionHandleWithBinaryFunction:recovered].name isEqual:@"airVisible"]);
    bd.name=@"unrecorded";
    CHECK(![archive newBinaryFunctionWithDescriptor:bd error:&error] && error);
    bd.name=@"airVisible";
    bd.functionDescriptor=entry(matrix,@"increment");
    CHECK(![archive newBinaryFunctionWithDescriptor:bd error:&error] && error);
    bd.functionDescriptor=entry(render,@"airVisible");
    cd.label=@"reopened";
    auto before=Library::threadCacheStats();
    auto compute=[archive newComputePipelineStateWithDescriptor:cd error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(compute && !error && [compute.label isEqual:@"reopened"]);
    auto &restored=[(xMetalComputePipelineState *)compute program]->binary();
    CHECK(restored.code_bytes==code.length && !std::memcmp(restored.code,code.bytes,code.length));
    auto raster=[archive newRenderPipelineStateWithDescriptor:rd error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(raster && !error);
    CHECK(![compute functionHandleWithBinaryFunction:recovered] &&
          ![raster functionHandleWithBinaryFunction:recovered stage:MTLRenderStageFragment]);
    auto dynamic=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=@[recovered];
    CHECK(![archive newRenderPipelineStateWithDescriptor:rd dynamicLinkingDescriptor:dynamic error:&error] && error);
    CHECK(![scriptCompiler newRenderPipelineStateWithDescriptor:rd dynamicLinkingDescriptor:dynamic
                                              compilerTaskOptions:nil error:&error] && error);
    auto delta=Library::threadCacheStats()-before;
    CHECK(delta.primaryHits==3 && delta.probes==3);
    MTL4ComputePipelineDescriptor *miss=[cd copy];
    [miss setMaxTotalThreadsPerThreadgroup:128];
    CHECK(![archive newComputePipelineStateWithDescriptor:miss error:&error] && error);
    miss=[cd copy];
    miss.options=[MTL4PipelineOptions new];
    miss.options.shaderReflection=MTL4ShaderReflectionBindingInfo;
    CHECK(![archive newComputePipelineStateWithDescriptor:miss error:&error] && error);
    miss=[cd copy];
    miss.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    CHECK(![archive newComputePipelineStateWithDescriptor:miss error:&error] && error);
    rd.colorAttachments[0].writeMask=MTLColorWriteMaskRed;
    CHECK(![archive newRenderPipelineStateWithDescriptor:rd error:&error] && error);
    rd.colorAttachments[0].writeMask=MTLColorWriteMaskAll;
    CHECK(![archive newRenderPipelineStateWithDescriptor:rd dynamicLinkingDescriptor:[MTL4RenderPipelineDynamicLinkingDescriptor new]
                                                  error:&error] && error);
    auto options=[MTL4CompilerTaskOptions new];
    options.lookupArchives=@[empty,archive];
    CHECK([scriptCompiler newBinaryFunctionWithDescriptor:bd compilerTaskOptions:options error:&error] && !error);
    auto compiler=[device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    before=Library::threadCacheStats();
    CHECK([compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:options error:&error] && !error);
    CHECK([compiler newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:options error:&error] && !error);
    CHECK((Library::threadCacheStats()-before).primaryHits==3);
    auto ready=dispatch_semaphore_create(0);
    auto task=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:options
        completionHandler:^(id<MTLComputePipelineState> p,NSError *e) {
            CHECK(p && !e && [p.label isEqual:@"reopened"]);
            dispatch_semaphore_signal(ready);
        }];
    options.lookupArchives=(id)@[[NSObject new]];
    waitFor(task,compiler,ready);
    options.lookupArchives=@[empty];
    CHECK([compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:options error:&error] && !error);
    options.lookupArchives=(id)@[[NSObject new]];
    CHECK(![compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:options error:&error] && error);
    auto data=[NSMutableData dataWithContentsOfURL:url];
    CHECK(data.length>code.length);
    static_cast<uint8_t *>(data.mutableBytes)[data.length-1]^=1;
    CHECK([data writeToURL:url atomically:YES] && ![device newArchiveWithURL:url error:&error] && error);
    [data setLength:16];
    CHECK([data writeToURL:url atomically:YES] && ![device newArchiveWithURL:url error:&error] && error);
    CHECK(![device newArchiveWithURL:dir error:&error] && error);
    error=nil;
    auto large=[NSFileHandle fileHandleForWritingToURL:url error:&error];
    CHECK(large && !error && [large truncateAtOffset:(65u<<20) error:&error]);
    CHECK([large closeAndReturnError:&error] && ![device newArchiveWithURL:url error:&error] && error);
    auto link=[dir URLByAppendingPathComponent:@"alias.bin"];
    CHECK([fm createSymbolicLinkAtURL:link withDestinationURL:emptyURL error:&error]);
    CHECK(![device newArchiveWithURL:link error:&error] && error);
    CHECK([archive newComputePipelineStateWithDescriptor:cd error:&error] && !error);
    CHECK([fm removeItemAtURL:dir error:&error]);
    std::puts("PASS Metal 4 archive reopen, exact A840 compute ISA, 3 decoded stages, visible AIR archive, ordered lookup, script and invalid files");
}
#endif

static void dynamicLibraries(id<MTLDevice> device,id<MTL4Compiler> compiler,id<MTLLibrary> source,
                             id<MTLLibrary> callers,id<MTLLibrary> matrix,id<MTLLibrary> definitions)
{
    NSError *error=nil;
    CHECK(source.type==MTLLibraryTypeDynamic && [source.installName isEqual:@"@rpath/Dynamic.metallib"]);
    auto url=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    @autoreleasepool {
        auto object=[device newDynamicLibrary:source error:&error];
        CHECK(object && !error && object.device==device && [object.installName isEqual:source.installName]);
        CHECK([object serializeToURL:url error:&error] && !error);
    }
    auto library=[compiler newDynamicLibraryWithURL:url error:&error];
    CHECK(library && !error && library.device==device && [library.installName isEqual:source.installName]);
    auto ready=dispatch_semaphore_create(0);
    auto task=[compiler newDynamicLibrary:source completionHandler:^(id<MTLDynamicLibrary> lib,NSError *failure) {
        CHECK(lib && !failure && lib.device==device && [lib.installName isEqual:source.installName]);
        dispatch_semaphore_signal(ready);
    }];
    waitFor(task,compiler,ready);
    task=[compiler newDynamicLibraryWithURL:url completionHandler:^(id<MTLDynamicLibrary> lib,NSError *failure) {
        CHECK(lib && !failure && lib.device==device && [lib.installName isEqual:source.installName]);
        dispatch_semaphore_signal(ready);
    }];
    waitFor(task,compiler,ready);
    auto cd=[MTL4ComputePipelineDescriptor new];
    cd.computeFunctionDescriptor=entry(callers,@"preloadedKernel");
    auto link=[MTL4PipelineStageDynamicLinkingDescriptor new];
    link.preloadedLibraries=@[library];
    auto cp=[compiler newComputePipelineStateWithDescriptor:cd dynamicLinkingDescriptor:link
                                       compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"preloaded compute %@",error);
    CHECK(cp && !error);
    auto rd=[MTL4RenderPipelineDescriptor new];
    rd.vertexFunctionDescriptor=entry(matrix,@"passVertex");
    rd.fragmentFunctionDescriptor=entry(callers,@"preloadedFragment");
    rd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<2;++i) {
        vd.attributes[i].format=MTLVertexFormatFloat4;
        vd.attributes[i].offset=16*i;
        vd.attributes[i].bufferIndex=0;
    }
    vd.layouts[0].stride=32;
    rd.vertexDescriptor=vd;
    auto renderLink=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    renderLink.fragmentLinkingDescriptor.preloadedLibraries=@[library];
    auto rp=[compiler newRenderPipelineStateWithDescriptor:rd dynamicLinkingDescriptor:renderLink
                                      compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"preloaded fragment %@",error);
    CHECK(rp && !error);
    auto named=[MTL4StaticLinkingDescriptor new];
    named.functionDescriptors=@[entry(definitions,@"scaleValue")];
    MTL4ComputePipelineDescriptor *mixed=[cd copy];
    mixed.computeFunctionDescriptor=entry(callers,@"mixedKernel");
    mixed.staticLinkingDescriptor=named;
    auto mcp=[compiler newComputePipelineStateWithDescriptor:mixed dynamicLinkingDescriptor:link
                                         compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"mixed compute %@",error);
    CHECK(mcp && !error);
    MTL4RenderPipelineDescriptor *both=[rd copy];
    both.fragmentFunctionDescriptor=entry(callers,@"mixedFragment");
    both.fragmentStaticLinkingDescriptor=named;
    auto mrp=[compiler newRenderPipelineStateWithDescriptor:both dynamicLinkingDescriptor:renderLink
                                        compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"mixed fragment %@",error);
    CHECK(mrp && !error);
    MTL4RenderPipelineDescriptor *vdesc=[rd copy];
    vdesc.vertexFunctionDescriptor=entry(callers,@"preloadedVertex");
    vdesc.fragmentFunctionDescriptor=entry(callers,@"linkedEcho");
    auto vlink=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    vlink.vertexLinkingDescriptor.preloadedLibraries=@[library];
    auto vp=[compiler newRenderPipelineStateWithDescriptor:vdesc dynamicLinkingDescriptor:vlink
                                       compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"preloaded vertex %@",error);
    CHECK(vp && !error && ![vp functionHandleWithName:@"airVisible" stage:MTLRenderStageVertex]);
    MTL4RenderPipelineDescriptor *vboth=[vdesc copy];
    vboth.vertexFunctionDescriptor=entry(callers,@"mixedVertex");
    vboth.vertexStaticLinkingDescriptor=named;
    vboth.fragmentFunctionDescriptor=entry(callers,@"linkedTint");
    MTL4RenderPipelineDynamicLinkingDescriptor *all=[vlink copy];
    all.fragmentLinkingDescriptor.preloadedLibraries=@[library];
    auto vfp=[compiler newRenderPipelineStateWithDescriptor:vboth dynamicLinkingDescriptor:all
                                        compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"mixed vertex and preloaded fragment %@",error);
    CHECK(vfp && !error && [vfp functionHandleWithName:@"scaleValue" stage:MTLRenderStageVertex] &&
          ![vfp functionHandleWithName:@"scaleValue" stage:MTLRenderStageFragment] &&
          ![vfp functionHandleWithName:@"airVisible" stage:MTLRenderStageVertex]);
    // The asynchronous PSO owns a complete snapshot of both stage lists.
    MTL4RenderPipelineDynamicLinkingDescriptor *asyncLinks=[all copy];
    MTL4RenderPipelineDescriptor *asyncDesc=[vboth copy];
    __block id<MTLRenderPipelineState> again=nil;
    task=[compiler newRenderPipelineStateWithDescriptor:asyncDesc dynamicLinkingDescriptor:asyncLinks
        compilerTaskOptions:nil completionHandler:^(id<MTLRenderPipelineState> state,NSError *err) {
            CHECK(state && !err);
            again=state;
            dispatch_semaphore_signal(ready);
        }];
    asyncLinks.vertexLinkingDescriptor.preloadedLibraries=@[];
    asyncLinks.fragmentLinkingDescriptor.preloadedLibraries=@[];
    asyncDesc.vertexFunctionDescriptor=nil;
    waitFor(task,compiler,ready);
    CHECK([again functionHandleWithName:@"scaleValue" stage:MTLRenderStageVertex] &&
          ![again functionHandleWithName:@"scaleValue" stage:MTLRenderStageFragment]);
    CHECK([mcp functionHandleWithName:@"scaleValue"] && ![mcp functionHandleWithName:@"airVisible"]);
    CHECK([mrp functionHandleWithName:@"scaleValue" stage:MTLRenderStageFragment] &&
          ![mrp functionHandleWithName:@"airVisible" stage:MTLRenderStageFragment]);
#if defined(XMETAL_APPLE_REFERENCE)
    auto input=[device newBufferWithLength:64 options:MTLResourceStorageModeShared];
    auto output=[device newBufferWithLength:64 options:MTLResourceStorageModeShared];
    for (unsigned i=0;i<16;++i) static_cast<float *>(input.contents)[i]=i;
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto encoder=[cmd computeCommandEncoder];
    [encoder setComputePipelineState:cp];
    [encoder setBuffer:input offset:0 atIndex:0];
    [encoder setBuffer:output offset:0 atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    [encoder endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted);
    for (unsigned i=0;i<16;++i) CHECK(static_cast<float *>(output.contents)[i]==2*i+1);
    cmd=[queue commandBuffer];
    encoder=[cmd computeCommandEncoder];
    [encoder setComputePipelineState:mcp];
    [encoder setBuffer:input offset:0 atIndex:0];
    [encoder setBuffer:output offset:0 atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    [encoder endEncoding];
    const float triangle[3][8]={{-1,-1,0,1},{3,-1,0,1},{-1,3,0,1}};
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
            width:4 height:4 mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget;
    td.storageMode=MTLStorageModeShared;
    auto target=[device newTextureWithDescriptor:td];
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=target;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto render=[cmd renderCommandEncoderWithDescriptor:pass];
    [render setRenderPipelineState:mrp];
    [render setVertexBytes:triangle length:sizeof(triangle) atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && target);
    for (unsigned i=0;i<16;++i) CHECK(static_cast<float *>(output.contents)[i]==4*(2*i+1));
    uint8_t pixels[64]{};
    [target getBytes:pixels bytesPerRow:16 fromRegion:MTLRegionMake2D(0,0,4,4) mipmapLevel:0];
    for (unsigned i=0;i<64;++i) CHECK(pixels[i]==(i/16+1)*32);
    for (id<MTLRenderPipelineState> state in @[vp,vfp]) {
        cmd=[queue commandBuffer];
        render=[cmd renderCommandEncoderWithDescriptor:pass];
        [render setRenderPipelineState:state];
        [render setVertexBytes:triangle length:sizeof(triangle) atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted);
        [target getBytes:pixels bytesPerRow:16 fromRegion:MTLRegionMake2D(0,0,4,4) mipmapLevel:0];
        for (uint8_t u:pixels) CHECK(u==(state==vp ? 4 : 36));
    }
    std::puts("PASS Apple GPU preloaded vertex, mixed vertex with independent fragment import, 32 RGBA8 pixels");
    std::puts("PASS Apple GPU mixed visible and preloaded AIR, 16 floats and 16 RGBA8 pixels");
#else
    CHECK(![device newDynamicLibrary:matrix error:&error] && [error.domain isEqual:MTLDynamicLibraryDomain]);
    CHECK(![compiler newDynamicLibrary:(id)[NSObject new] error:&error] && error);
    auto compiled=[](id<MTLComputePipelineState> pipeline) {
        std::array<xmetal::air::TextureFormat,128> formats{};
        std::array<uint32_t,31> memory{};
        IOReturn status=0;
        auto variant=[(xMetalComputePipelineState *)pipeline generalVariantForLocalSize:(std::array<uint32_t,3>{16,1,1})
                                      storageFormats:formats threadgroupBytes:memory
                                      nonUniformGrid:NO status:&status];
        return !status && variant && variant->primary && sm8850gpu::compute::supportsGeneralCompute(*variant->primary);
    };
    CHECK(compiled(cp) && compiled(mcp));
    CHECK(![cp functionHandleWithName:@"scaleValue"] && ![cp functionHandleWithName:@"airVisible"]);
    CHECK(![rp functionHandleWithName:@"scaleValue" stage:MTLRenderStageFragment] &&
          ![rp functionHandleWithName:@"airVisible" stage:MTLRenderStageFragment]);
    const auto &plain=[(xMetalRenderPipelineState *)rp fragment]->binary();
    const auto &scaled=[(xMetalRenderPipelineState *)mrp fragment]->binary();
    CHECK(plain.code && scaled.code && plain.code_bytes && scaled.code_bytes &&
          (plain.code_bytes!=scaled.code_bytes || std::memcmp(plain.code,scaled.code,plain.code_bytes)));
    const auto &vs=[(xMetalRenderPipelineState *)vp vertex]->binary();
    const auto &mix=[(xMetalRenderPipelineState *)vfp vertex]->binary();
    const auto &roundtrip=[(xMetalRenderPipelineState *)again vertex]->binary();
    CHECK(vs.code && mix.code && vs.code_bytes && mix.code_bytes &&
          (vs.code_bytes!=mix.code_bytes || std::memcmp(vs.code,mix.code,vs.code_bytes)));
    CHECK(mix.code_bytes==roundtrip.code_bytes && !std::memcmp(mix.code,roundtrip.code,mix.code_bytes));
    auto rejectVertex=[&](MTL4RenderPipelineDescriptor *desc,MTL4RenderPipelineDynamicLinkingDescriptor *ls) {
        CHECK(![compiler newRenderPipelineStateWithDescriptor:desc dynamicLinkingDescriptor:ls
                                                compilerTaskOptions:nil error:&error] && error);
    };
    rejectVertex(vdesc,nil);
    rejectVertex(vdesc,renderLink);
    rejectVertex(vboth,vlink);
    rejectVertex(vboth,renderLink);
    MTL4RenderPipelineDynamicLinkingDescriptor *wrong=[all copy];
    wrong.vertexLinkingDescriptor.preloadedLibraries=@[library,library];
    rejectVertex(vboth,wrong);
    wrong.vertexLinkingDescriptor.preloadedLibraries=(id)@[[NSObject new]];
    rejectVertex(vboth,wrong);
    wrong.vertexLinkingDescriptor.preloadedLibraries=@[library];
    wrong.vertexLinkingDescriptor.maxCallStackDepth=2;
    rejectVertex(vboth,wrong);
    MTL4RenderPipelineDescriptor *mismatch=[vboth copy];
    mismatch.vertexDescriptor.attributes[0].format=MTLVertexFormatInvalid;
    rejectVertex(mismatch,all);
    mismatch=[vboth copy];
    mismatch.inputPrimitiveTopology=MTLPrimitiveTopologyClassPoint;
    rejectVertex(mismatch,all);
    mismatch=[vboth copy];
    mismatch.vertexStaticLinkingDescriptor=nil;
    rejectVertex(mismatch,all);
    auto deny=[&](MTL4StaticLinkingDescriptor *list) {
        mismatch.vertexStaticLinkingDescriptor=list;
        rejectVertex(mismatch,all);
        mixed.staticLinkingDescriptor=list;
        both.fragmentStaticLinkingDescriptor=list;
        CHECK(![compiler newComputePipelineStateWithDescriptor:mixed dynamicLinkingDescriptor:link
                                             compilerTaskOptions:nil error:&error] && error);
        CHECK(![compiler newRenderPipelineStateWithDescriptor:both dynamicLinkingDescriptor:renderLink
                                            compilerTaskOptions:nil error:&error] && error);
    };
    auto bad=[MTL4StaticLinkingDescriptor new];
    bad.functionDescriptors=@[entry(definitions,@"scaleValue"),entry(definitions,@"scaleValue")];
    deny(bad);
    bad.functionDescriptors=@[entry(definitions,@"invokeRuntime")];
    deny(bad);
    bad.functionDescriptors=named.functionDescriptors;
    bad.privateFunctionDescriptors=named.functionDescriptors;
    deny(bad);
    bad.privateFunctionDescriptors=nil;
    bad.groups=@{@"color":named.functionDescriptors};
    deny(bad);
    bad.groups=nil;
    bad.functionDescriptors=(id)@[[NSObject new]];
    deny(bad);
    auto hidden=[MTL4StaticLinkingDescriptor new];
    hidden.privateFunctionDescriptors=named.functionDescriptors;
    mismatch.vertexStaticLinkingDescriptor=hidden;
    auto hvp=[compiler newRenderPipelineStateWithDescriptor:mismatch dynamicLinkingDescriptor:all
                                        compilerTaskOptions:nil error:&error];
    CHECK(hvp && !error && ![hvp functionHandleWithName:@"scaleValue" stage:MTLRenderStageVertex]);
    const auto &privateVS=[(xMetalRenderPipelineState *)hvp vertex]->binary();
    CHECK(privateVS.code_bytes==mix.code_bytes && !std::memcmp(privateVS.code,mix.code,mix.code_bytes));
    mixed.staticLinkingDescriptor=hidden;
    both.fragmentStaticLinkingDescriptor=hidden;
    auto hcp=[compiler newComputePipelineStateWithDescriptor:mixed dynamicLinkingDescriptor:link
                                         compilerTaskOptions:nil error:&error];
    CHECK(hcp && !error && compiled(hcp) && ![hcp functionHandleWithName:@"scaleValue"]);
    auto hrp=[compiler newRenderPipelineStateWithDescriptor:both dynamicLinkingDescriptor:renderLink
                                        compilerTaskOptions:nil error:&error];
    CHECK(hrp && !error && ![hrp functionHandleWithName:@"scaleValue" stage:MTLRenderStageFragment]);
    const auto &same=[(xMetalRenderPipelineState *)hrp fragment]->binary();
    CHECK(same.code_bytes==scaled.code_bytes && !std::memcmp(same.code,scaled.code,scaled.code_bytes));
    CHECK([mcp functionHandleWithName:@"scaleValue"] && compiled(mcp));
    std::puts("PASS A840 mixed dynamic imports, public/private static links, distinct ISA and 10 rejected lists");
    auto unlinked=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error];
    CHECK(!unlinked && error);
    CHECK(![compiler newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil error:&error] && error);
    renderLink.vertexLinkingDescriptor.preloadedLibraries=@[library];
    CHECK(![compiler newRenderPipelineStateWithDescriptor:rd dynamicLinkingDescriptor:renderLink
                                     compilerTaskOptions:nil error:&error] && error);
    auto reject=[&](NSArray *libs) {
        link.preloadedLibraries=libs;
        CHECK(![compiler newComputePipelineStateWithDescriptor:cd dynamicLinkingDescriptor:link
                                          compilerTaskOptions:nil error:&error] && error);
    };
    reject(@[library,library]);
    reject(@[[NSObject new]]);
    Events otherEvents;
    @autoreleasepool {
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(otherEvents),session));
        id<MTLDevice> other=(id)[[xMetalDevice alloc] initWithSession:session];
        CHECK(![other newDynamicLibrary:source error:&error] && error);
        auto foreign=[other newDynamicLibraryWithURL:url error:&error];
        CHECK(foreign && !error);
        MTL4RenderPipelineDynamicLinkingDescriptor *alien=[all copy];
        alien.vertexLinkingDescriptor.preloadedLibraries=@[foreign];
        rejectVertex(vboth,alien);
        reject(@[foreign]);
        std::puts("PASS A840 preloaded and mixed VS, independent FS, immutable async PSO, identical private ISA, 16 rejects");
        link.preloadedLibraries=@[];
    }
    auto data=[NSMutableData dataWithContentsOfURL:url];
    CHECK(data.length>256);
    static_cast<uint8_t *>(data.mutableBytes)[data.length/2]^=1;
    CHECK([data writeToURL:url atomically:YES] && ![device newDynamicLibraryWithURL:url error:&error] && error);
    data.length=18;
    CHECK([data writeToURL:url atomically:YES] && ![compiler newDynamicLibraryWithURL:url error:&error] && error);
    auto remote=[NSURL URLWithString:@"https://example.invalid/lib"];
    CHECK(![library serializeToURL:remote error:&error] && error);
    CHECK(![device newDynamicLibraryWithURL:remote error:&error] && error);
#endif
    CHECK([NSFileManager.defaultManager removeItemAtURL:url error:&error]);
    std::puts("PASS Metal 4 dynamic AIR, install name, device and compiler reopen, compute and fragment preloading");
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
#if !defined(XMETAL_APPLE_REFERENCE)
    Events events;
#endif
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        auto device=MTLCreateSystemDefaultDevice();
#else
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
#endif
        auto load=[&](NSString *file)->id<MTLLibrary> {
            auto path=[[NSString stringWithUTF8String:argv[1]] stringByAppendingPathComponent:file];
            auto data=[NSData dataWithContentsOfFile:path];
            CHECK(data.length);
            auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            NSError *e=nil;
            auto lib=[device newLibraryWithData:bytes error:&e];
            CHECK(lib && !e);
            return (id)lib;
        };
        NSError *error=nil;
        auto desc=[MTL4CompilerDescriptor new];
        desc.label=@"compiler";
        auto compiler=[device newCompilerWithDescriptor:desc error:&error];
        CHECK(compiler && !error && compiler.device==(id)device);
#if !defined(XMETAL_APPLE_REFERENCE)
        CHECK([compiler.label isEqual:@"compiler"] && !compiler.pipelineDataSetSerializer);
#endif
        auto matrix=load(@"matrix.metallib");
        dynamicLibraries((id)device,compiler,load(@"dynamic.metallib"),load(@"dynamic-calls.metallib"),matrix,
                         load(@"runtime-tables.metallib"));
#if !defined(XMETAL_APPLE_REFERENCE)
        archives((id)device,matrix,load(@"render-checks.metallib"));
#endif
        auto cd=[MTL4ComputePipelineDescriptor new];
        cd.options=[MTL4PipelineOptions new];
        cd.computeFunctionDescriptor=entry(matrix,@"increment");
        cd.label=@"increment";
        cd.requiredThreadsPerThreadgroup=MTLSizeMake(64,1,1);
        cd.maxTotalThreadsPerThreadgroup=64;
        auto taskOptions=[MTL4CompilerTaskOptions new];
        auto p=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:taskOptions error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(p && !error && p.device==(id)device && p.requiredThreadsPerThreadgroup.width==64);
#if !defined(XMETAL_APPLE_REFERENCE)
        MTL4ComputePipelineDescriptor *scheduling=[cd copy];
        if ([scheduling respondsToSelector:@selector(setForwardProgressUsage:)] &&
            [scheduling respondsToSelector:@selector(setOptimizeForPersistentKernel:)]) {
            scheduling.forwardProgressUsage=MTLForwardProgressUsageSIMDGroupParallel;
            CHECK(![compiler newComputePipelineStateWithDescriptor:scheduling compilerTaskOptions:nil error:&error] &&
                  [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorUnsupported);
            scheduling.forwardProgressUsage=MTLForwardProgressUsageAutomatic;
            scheduling.optimizeForPersistentKernel=YES;
            CHECK(![compiler newComputePipelineStateWithDescriptor:scheduling compilerTaskOptions:nil error:&error] &&
                  [error.domain isEqual:MTLLibraryErrorDomain] && error.code==MTLLibraryErrorUnsupported);
            scheduling.optimizeForPersistentKernel=NO;
            scheduling.forwardProgressUsage=MTLForwardProgressUsageWeak;
            auto weak=[compiler newComputePipelineStateWithDescriptor:scheduling compilerTaskOptions:nil error:&error];
            CHECK(weak && !error && weak.forwardProgressUsage==MTLForwardProgressUsageWeak);
            std::puts("PASS unsupported compute scheduling and explicit weak mode");
        }
#endif
        auto ready=dispatch_semaphore_create(0);
        __block unsigned callbacks=0;
        auto t=[compiler newComputePipelineStateWithDescriptor:cd dynamicLinkingDescriptor:nil compilerTaskOptions:taskOptions
            completionHandler:^(id<MTLComputePipelineState> result,NSError *e) {
                CHECK(result && !e && [result.label isEqual:@"increment"]);
                CHECK(result.requiredThreadsPerThreadgroup.width==64);
                ++callbacks;
                dispatch_semaphore_signal(ready);
            }];
        cd.label=@"changed";
        cd.computeFunctionDescriptor=nil;
#if !defined(XMETAL_APPLE_REFERENCE)
        cd.options.shaderReflection=MTL4ShaderReflectionBindingInfo;
        cd.options=nil;
#endif
        waitFor(t,compiler,ready);
        CHECK(callbacks==1);
        std::puts("PASS Metal 4 compute PSO, asynchronous snapshot, task identity and wait");
        auto rd=[MTL4RenderPipelineDescriptor new];
        rd.options=[MTL4PipelineOptions new];
        rd.vertexFunctionDescriptor=entry(matrix,@"passVertex");
        rd.fragmentFunctionDescriptor=entry(matrix,@"passFragment");
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<2;++i) {
            vd.attributes[i].format=MTLVertexFormatFloat4;
            vd.attributes[i].offset=16*i;
            vd.attributes[i].bufferIndex=0;
        }
        vd.layouts[0].stride=32;
        rd.vertexDescriptor=vd;
        rd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        rd.label=@"triangle";
        auto r=[compiler newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(r && !error && r.device==(id)device);
#if !defined(XMETAL_APPLE_REFERENCE)
        MTL4RenderPipelineDescriptor *base=[rd copy];
        base.colorAttachments[0].writeMask=MTLColorWriteMaskUnspecialized;
        base.colorAttachments[0].blendingState=MTL4BlendStateUnspecialized;
        base.colorAttachments[0].sourceRGBBlendFactor=MTLBlendFactorUnspecialized;
        auto original=[compiler newRenderPipelineStateWithDescriptor:base compilerTaskOptions:nil error:&error];
        CHECK(original && !error && [(xMetalRenderPipelineState *)original blend].targets[0].mask==15);
        base.colorAttachments[0].writeMask=MTLColorWriteMaskNone;
        auto formatSpec=(MTL4RenderPipelineDescriptor *)[original newRenderPipelineDescriptorForSpecialization];
        CHECK(formatSpec.colorAttachments[0].writeMask==MTLColorWriteMaskUnspecialized);
        formatSpec.vertexFunctionDescriptor=nil;
        formatSpec.colorAttachments[0].writeMask=MTLColorWriteMaskBlue;
        formatSpec.colorAttachments[0].blendingState=MTL4BlendStateEnabled;
        formatSpec.colorAttachments[0].destinationRGBBlendFactor=MTLBlendFactorOne;
        auto specialized=[compiler newRenderPipelineStateBySpecializationWithDescriptor:formatSpec pipeline:original error:&error];
        CHECK(specialized && !error && ![specialized newRenderPipelineDescriptorForSpecialization]);
        auto blend=[(xMetalRenderPipelineState *)specialized blend].targets[0];
        CHECK(blend.mask==4 && blend.enabled);
        CHECK(![compiler newRenderPipelineStateBySpecializationWithDescriptor:formatSpec pipeline:specialized error:&error] && error);
        t=[compiler newRenderPipelineStateBySpecializationWithDescriptor:formatSpec pipeline:original
            completionHandler:^(id<MTLRenderPipelineState> result,NSError *e) {
                CHECK(result && !e && [(xMetalRenderPipelineState *)result blend].targets[0].mask==4);
                dispatch_semaphore_signal(ready);
            }];
        formatSpec.colorAttachments[0].writeMask=MTLColorWriteMaskGreen;
        waitFor(t,compiler,ready);
        std::puts("PASS Metal 4 synchronous and asynchronous PSO specialization, masks and one-shot semantics");
#endif
        t=[compiler newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil
            completionHandler:^(id<MTLRenderPipelineState> result,NSError *e) {
                CHECK(result && !e && [result.label isEqual:@"triangle"]);
                ++callbacks;
                dispatch_semaphore_signal(ready);
            }];
        rd.vertexFunctionDescriptor=nil;
        rd.colorAttachments[0].pixelFormat=MTLPixelFormatInvalid;
#if !defined(XMETAL_APPLE_REFERENCE)
        rd.options.shaderReflection=MTL4ShaderReflectionBindingInfo;
#endif
        waitFor(t,compiler,ready);
        CHECK(callbacks==2);
        auto td=[MTL4TileRenderPipelineDescriptor new];
        td.tileFunctionDescriptor=entry(load(@"render-checks.metallib"),@"gatherPixels");
        td.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto tile=[compiler newRenderPipelineStateWithDescriptor:td compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(tile && !error && tile.device==(id)device);
        std::puts("PASS Metal 4 render PSO, asynchronous attachments and tile PSO");
        auto spec=[MTL4SpecializedFunctionDescriptor new];
        spec.functionDescriptor=entry(load(@"Choices.metallib"),@"strongGear");
        spec.specializedName=@"mask";
        auto values=[MTLFunctionConstantValues new];
        uint32_t word=93;
        [values setConstantValue:&word type:MTLDataTypeUInt atIndex:2];
        spec.constantValues=values;
        cd.computeFunctionDescriptor=spec;
        p=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(p && !error);
#if !defined(XMETAL_APPLE_REFERENCE)
        auto actual=[(xMetalComputePipelineState *)p program];
        cd.computeFunctionDescriptor=entry(load(@"FixedChoices.metallib"),@"mask93");
        auto fixed=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error];
        auto expected=[(xMetalComputePipelineState *)fixed program];
        CHECK(actual && expected && !error);
        const auto &a=actual->binary(),&b=expected->binary();
        CHECK(a.code_bytes && a.code_bytes==b.code_bytes && !std::memcmp(a.code,b.code,a.code_bytes));
        std::puts("PASS Metal 4 specialization matches complete A840 mask93 ISA");
        cd.computeFunctionDescriptor=entry(matrix,@"noSuchFunction");
        t=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil
            completionHandler:^(id<MTLComputePipelineState> result,NSError *e) {
                CHECK(!result && e);
                ++callbacks;
                dispatch_semaphore_signal(ready);
            }];
        waitFor(t,compiler,ready);
        CHECK(callbacks==3);
        cd.computeFunctionDescriptor=entry(matrix,@"increment");
        cd.supportBinaryLinking=YES;
        CHECK([compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error] && !error);
        cd.supportBinaryLinking=NO;
        cd.options=[MTL4PipelineOptions new];
        cd.options.shaderReflection=MTL4ShaderReflectionBindingInfo;
        p=[compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error];
        CHECK(p && !error && p.reflection.bindings.count==2);
        CHECK([p.reflection.bindings[0].name isEqualToString:@"src"]);
        cd.options.shaderReflection=MTL4ShaderReflection(1u<<12);
        CHECK(![compiler newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&error] && error);
        auto ld=[MTL4LibraryDescriptor new];
        t=[compiler newLibraryWithDescriptor:ld completionHandler:^(id<MTLLibrary> lib,NSError *e) {
            CHECK(!lib && e);
            ++callbacks;
            dispatch_semaphore_signal(ready);
        }];
        waitFor(t,compiler,ready);
        CHECK(callbacks==4);
        std::puts("PASS Metal 4 compiler errors, linking, reflection, missing source and exactly-once callbacks");
#endif
    }
}
