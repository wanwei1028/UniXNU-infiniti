// SPDX-License-Identifier: BSD-2-Clause-Patent
// Input is the SDK-specific metallib of fixtures/{increment,draw}.metal.
// Build a second time with XMETAL_APPLE_REFERENCE for a public Metal comparison.
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <memory>
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Descriptor = MTLRenderPipelineDescriptor;
using Compute = id<MTLComputePipelineState>;
using Render = id<MTLRenderPipelineState>;
#else
#import "../xMetalRender.h"
#include "HostChannel.hpp"
#include "xMetalAir.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Descriptor = xMetalRenderPipelineDescriptor;
using Compute = xMetalComputePipelineState *;
using Render = xMetalRenderPipelineState *;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (Testing)
- (const xmetal::air::Shader *)program;
@end
@interface xMetalRenderPipelineState (Testing)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end
@interface UnrelatedPipeline : NSObject <NSCopying>
@end
@implementation UnrelatedPipeline
- (id)copyWithZone:(NSZone *)zone { (void)zone; std::abort(); }
@end
#endif

namespace {
Descriptor *makePipeline(Library library)
{
    auto pipeline = [Descriptor new];
    pipeline.vertexFunction = [library newFunctionWithName:@"passVertex"];
    pipeline.fragmentFunction = [library newFunctionWithName:@"passFragment"];
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    for (unsigned i = 0; i < 2; ++i) {
        layout.attributes[i].format = MTLVertexFormatFloat4;
        layout.attributes[i].offset = i * 16;
        layout.attributes[i].bufferIndex = 0;
    }
    layout.layouts[0].stride = 32;
    pipeline.vertexDescriptor = layout;
#ifdef XMETAL_APPLE_REFERENCE
    pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
#else
    pipeline.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
#endif
    return pipeline;
}

constexpr unsigned batch = 8;
struct Results {
    std::atomic<unsigned> seen{0};
    Compute kernels[batch]{};
    Render graphics[batch]{};
    dispatch_group_t group = dispatch_group_create();

    void once(unsigned index)
    {
        unsigned bit = 1u << index;
        CHECK(!(seen.fetch_or(bit) & bit));
    }
    void wait(unsigned count)
    {
        CHECK(!dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)));
        CHECK(seen.load() == (1u << count) - 1);
    }
};

constexpr auto strict = MTLPipelineOptionFailOnBinaryArchiveMiss;

id<MTLBinaryArchive> emptyArchive(Device device)
{
    NSError *error = nil;
    auto archive = [(id<MTLDevice>)device newBinaryArchiveWithDescriptor:[MTLBinaryArchiveDescriptor new] error:&error];
    CHECK(archive && !error && archive.device == (id)device);
    return archive;
}

void archiveOptions(Device d, Library library)
{
    auto kernel = [library newFunctionWithName:@"increment"];
    auto compute = [MTLComputePipelineDescriptor new];
    compute.computeFunction = (id)kernel;
    auto render = makePipeline(library);
    NSError *error = nil;
    MTLComputePipelineReflection *cr = nil;
    MTLRenderPipelineReflection *rr = nil;
    CHECK([d newComputePipelineStateWithFunction:kernel options:strict reflection:&cr error:&error] &&
          !error && cr.bindings.count == 2);
    CHECK([d newRenderPipelineStateWithDescriptor:render options:strict reflection:&rr error:&error] &&
          !error && rr && !rr.fragmentBindings.count);
    for (unsigned i = 0; i < 2; ++i) {
        compute.binaryArchives = i ? @[] : nil;
        CHECK([d newComputePipelineStateWithDescriptor:compute options:strict reflection:&cr error:&error] &&
              !error && cr.bindings.count == 2);
    }
    auto callbacks = std::make_shared<Results>();
    for (unsigned i = 0; i < 3; ++i) dispatch_group_enter(callbacks->group);
    auto ready = ^(unsigned index, id p, id r, NSError *e) {
        CHECK(p && r && !e);
        callbacks->once(index);
        dispatch_group_leave(callbacks->group);
    };
    [d newComputePipelineStateWithFunction:kernel options:strict
        completionHandler:^(Compute p, MTLComputePipelineReflection *r, NSError *e) { ready(0,p,r,e); }];
    [d newComputePipelineStateWithDescriptor:compute options:strict
        completionHandler:^(Compute p, MTLComputePipelineReflection *r, NSError *e) { ready(1,p,r,e); }];
    [d newRenderPipelineStateWithDescriptor:render options:strict
        completionHandler:^(Render p, MTLRenderPipelineReflection *r, NSError *e) { ready(2,p,r,e); }];
    callbacks->wait(3);

    auto archive = emptyArchive(d);
    compute.binaryArchives = @[archive];
    cr = nil;
    CHECK(![d newComputePipelineStateWithDescriptor:compute options:strict reflection:&cr error:&error] &&
          error.code == MTLLibraryErrorCompileFailure && !cr);
    error = nil;
    CHECK([d newComputePipelineStateWithDescriptor:compute options:MTLPipelineOptionNone reflection:&cr error:&error] &&
          !error && !cr);
#ifdef XMETAL_APPLE_REFERENCE
    render.binaryArchives = @[archive];
    rr = nil;
    CHECK(![d newRenderPipelineStateWithDescriptor:render options:strict reflection:&rr error:&error] &&
          error.code == MTLLibraryErrorCompileFailure && !rr);
    error = nil;
    CHECK([d newRenderPipelineStateWithDescriptor:render options:MTLPipelineOptionNone reflection:&rr error:&error] &&
          !error && !rr);
#else
    auto sdk = [MTLRenderPipelineDescriptor new];
    sdk.vertexDescriptor = render.vertexDescriptor;
    sdk.colorAttachments[0].pixelFormat = render.colorPixelFormat;
    sdk.binaryArchives = @[archive];
    CHECK([d newRenderPipelineStateWithDescriptor:sdk vertexFunction:render.vertexFunction
                                fragmentFunction:render.fragmentFunction error:&error] && !error);
#endif
    std::puts("PASS PSO archive options, no lookup with reflection and optional miss compilation");
}

#ifdef XMETAL_APPLE_REFERENCE
void execute(Device device, Compute state)
{
    auto src = [device newBufferWithLength:128 * 4 options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithLength:128 * 4 options:MTLResourceStorageModeShared];
    auto values = static_cast<uint32_t *>(src.contents);
    auto result = static_cast<uint32_t *>(dst.contents);
    CHECK(values && result);
    for (unsigned i = 0; i < 128; ++i) values[i] = 31 * i;
    auto queue = [device newCommandQueue];
    auto command = [queue commandBuffer];
    auto encoder = [command computeCommandEncoder];
    [encoder setComputePipelineState:state];
    [encoder setBuffer:src offset:0 atIndex:0];
    [encoder setBuffer:dst offset:0 atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    CHECK(command.status == MTLCommandBufferStatusCompleted && !command.error);
    for (unsigned i = 0; i < 128; ++i) CHECK(result[i] == values[i] + 7);
}
#else
Device openPeer(Events &events)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}
void rejectInvalid(Device d, Device peer, Library library)
{
    auto kernel = [library newFunctionWithName:@"increment"];
    auto wrongStage = [library newFunctionWithName:@"passVertex"];
    auto valid = makePipeline(library);
    auto invalid = makePipeline(library);
    invalid.vertexDescriptor.layouts[0].stride = 1;
    NSError *error = nil;
    MTLComputePipelineReflection *cr = nil;
    MTLRenderPipelineReflection *rr = nil;
    auto compute = [MTLComputePipelineDescriptor new];
    compute.computeFunction = (id)kernel;
    auto render = [MTLRenderPipelineDescriptor new];
    render.vertexDescriptor = valid.vertexDescriptor;
    render.colorAttachments[0].pixelFormat = valid.colorPixelFormat;
    auto foreign = emptyArchive(peer);
    compute.binaryArchives = render.binaryArchives = @[foreign];
    CHECK(![d newComputePipelineStateWithDescriptor:compute options:MTLPipelineOptionNone
                                       reflection:&cr error:&error] && error && !cr);
    error = nil;
    CHECK(![d newRenderPipelineStateWithDescriptor:render vertexFunction:valid.vertexFunction
                                 fragmentFunction:valid.fragmentFunction error:&error] && error);
    render.vertexFunction = (id)valid.vertexFunction;
    render.fragmentFunction = (id)valid.fragmentFunction;
    compute.binaryArchives = render.binaryArchives = @[emptyArchive(d)];
    error = nil;
    CHECK(![d newRenderPipelineStateWithDescriptor:render options:strict reflection:&rr error:&error] &&
          error.code == MTLLibraryErrorCompileFailure && !rr);
    auto bad = std::make_shared<Results>();
    for (unsigned i = 0; i < 7; ++i) dispatch_group_enter(bad->group);
    auto check = ^(unsigned index, id state, id reflection, NSError *e) {
        CHECK(!state && !reflection && e);
        if (index < 2) CHECK(e.code == MTLLibraryErrorCompileFailure);
        bad->once(index);
        dispatch_group_leave(bad->group);
    };
    [d newComputePipelineStateWithDescriptor:compute options:strict
        completionHandler:^(Compute s, MTLComputePipelineReflection *r, NSError *e) { check(0,s,r,e); }];
    [d newRenderPipelineStateWithDescriptor:render options:strict
        completionHandler:^(Render s, MTLRenderPipelineReflection *r, NSError *e) { check(1,s,r,e); }];
    [d newComputePipelineStateWithFunction:wrongStage completionHandler:^(Compute s, NSError *e) { check(2,s,nil,e); }];
    [d newRenderPipelineStateWithDescriptor:invalid completionHandler:^(Render s, NSError *e) { check(3,s,nil,e); }];
    [peer newComputePipelineStateWithFunction:kernel completionHandler:^(Compute s, NSError *e) { check(4,s,nil,e); }];
    [peer newRenderPipelineStateWithDescriptor:valid completionHandler:^(Render s, NSError *e) { check(5,s,nil,e); }];
    [d newRenderPipelineStateWithDescriptor:[UnrelatedPipeline new]
        completionHandler:^(Render s, NSError *e) { check(6,s,nil,e); }];
    bad->wait(7);
}
#endif

void run(NSString *file)
{
#ifdef XMETAL_APPLE_REFERENCE
    Device d = MTLCreateSystemDefaultDevice();
#else
    // Events must outlive the worker autorelease pools after the final callback.
    static Events events, other;
    Device d = openPeer(events);
#endif
    auto data = [NSData dataWithContentsOfFile:file];
    CHECK(d && data.length);
    auto bytes = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    auto library = [d newLibraryWithData:bytes error:&error];
    auto kernel = [library newFunctionWithName:@"increment"];
    CHECK(library && kernel && !error);
#ifndef XMETAL_APPLE_REFERENCE
    rejectInvalid(d, openPeer(other), library);
    CHECK(!events.allocations && !events.submissions && !other.allocations && !other.submissions);
#endif
    auto results = std::make_shared<Results>();
    for (unsigned i = 0; i < batch; ++i) @autoreleasepool {
        auto pipeline = makePipeline(library);
        dispatch_group_enter(results->group);
        dispatch_group_enter(results->group);
        auto compute = ^(Compute state, NSError *e) {
            CHECK(state && !e && state.device == d);
            results->once(i);
            results->kernels[i] = state;
            // Check reentrant state creation without holding compiler locks.
            if (i == 0) CHECK([d newComputePipelineStateWithFunction:kernel error:nullptr]);
            dispatch_group_leave(results->group);
        };
        auto render = ^(Render state, NSError *e) {
            CHECK(state && !e && state.device == d);
            results->once(i + batch);
            results->graphics[i] = state;
            dispatch_group_leave(results->group);
        };
        if (i & 1u) {
            [d newComputePipelineStateWithFunction:kernel options:MTLPipelineOptionNone
                completionHandler:^(Compute s, MTLComputePipelineReflection *r, NSError *e) {
                    CHECK(!r);
                    compute(s,e);
                }];
            [d newRenderPipelineStateWithDescriptor:pipeline options:MTLPipelineOptionNone
                completionHandler:^(Render s, MTLRenderPipelineReflection *r, NSError *e) {
                    CHECK(!r);
                    render(s,e);
                }];
        } else {
            [d newComputePipelineStateWithFunction:kernel completionHandler:compute];
            [d newRenderPipelineStateWithDescriptor:pipeline completionHandler:render];
        }
        // Mutating the caller's descriptor must never race asynchronous compilation.
        pipeline.vertexDescriptor.layouts[0].stride = 1;
        pipeline.fragmentFunction = nil;
    }
    results->wait(2 * batch);
    MTLComputePipelineReflection *cr = nil;
    MTLRenderPipelineReflection *rr = nil;
    auto c = [d newComputePipelineStateWithFunction:kernel options:MTLPipelineOptionNone reflection:&cr error:&error];
    CHECK(c && c.device == d && !cr && !error);
    auto r = [d newRenderPipelineStateWithDescriptor:makePipeline(library) options:MTLPipelineOptionNone
                                          reflection:&rr error:&error];
    CHECK(r && r.device == d && !rr && !error);
    archiveOptions(d,library);
#ifdef XMETAL_APPLE_REFERENCE
    execute(d, results->kernels[0]);
    execute(d, results->kernels[1]);
    std::puts("PASS Metal PSO reference, 19 async + 8 sync, 2 archive misses, 256 kernel results");
#else
    CHECK(c.program && r.vertex && r.fragment);
    for (unsigned i = 0; i < batch; ++i) {
        CHECK(c.program == results->kernels[i].program);
        CHECK(r.vertex == results->graphics[i].vertex && r.fragment == results->graphics[i].fragment);
    }
    CHECK(events.allocations == 3 && !events.submissions);
    std::puts("PASS xMetal PSO factories, 19 async + 8 sync, 11 rejections, 3 native program uploads");
#endif
}
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 2);
        run([NSString stringWithUTF8String:argv[1]]);
    }
    return 0;
}
