// SPDX-License-Identifier: BSD-2-Clause-Patent
// Build with XMETAL_APPLE_REFERENCE for independent public Metal blit
// results. The normal test uses actual native batches and host retirement.
#import <Metal/Metal.h>
#include <array>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <thread>
#ifdef XMETAL_APPLE_REFERENCE
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
using Device = id<MTLDevice>;
using Command = id<MTLCommandBuffer>;
using BufferObject = id<MTLBuffer>;
using Fence = id<MTLFence>;
#else
#import "../xMetalRender.h"
#include "TimelineChannel.hpp"
#include "xMetalAir.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using Command = xMetalCommandBuffer *;
using BufferObject = xMetalBuffer *;
using Fence = xMetalFence *;
@interface xMetalComputePipelineState (FenceTesting)
- (const xmetal::air::Shader *)program;
@end
@interface xMetalRenderPipelineState (FenceTesting)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end
@interface xMetalDevice (FenceTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

namespace {
constexpr size_t bytes = 4096;
BufferObject filled(Device device, uint8_t value)
{
    auto buffer = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    CHECK(buffer && buffer.contents);
    std::memset(buffer.contents,value,bytes);
    return buffer;
}

void blit(Command cmd, BufferObject src, BufferObject dst, Fence wait, Fence signal)
{
    auto e = [cmd blitCommandEncoder];
    CHECK(e);
    if (wait) [e waitForFence:wait];
    [e copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:bytes];
    if (signal) [e updateFence:signal];
    [e endEncoding];
}

void done(Command command)
{
    [command waitUntilCompleted];
    if (command.error) std::fprintf(stderr, "Command failed %s\n", command.error.description.UTF8String);
    CHECK(command.status == MTLCommandBufferStatusCompleted && !command.error);
}

void chain(Device d)
{
    auto fence = [d newFence];
    CHECK(fence && fence.device == d);
    fence.label = @"three encoders";
    CHECK([fence.label isEqualToString:@"three encoders"]);
    auto a = filled(d,0x31), b = filled(d,0x75), c = filled(d,0x9c), out = filled(d,0x20);
    auto queue = [d newCommandQueue];
    auto command = [queue commandBuffer];
    __block unsigned scheduled = 0, completed = 0;
    [command addScheduledHandler:^(Command cb) { CHECK(cb.device == d); ++scheduled; }];
    [command addCompletedHandler:^(Command cb) { CHECK(cb.device == d); ++completed; }];
    blit(command,a,b,nil,fence);
    blit(command,b,c,fence,fence);
    blit(command,c,out,fence,nil);
    [command commit];
    done(command);
    CHECK(scheduled == 1 && completed == 1);
    CHECK(!std::memcmp(a.contents,out.contents,bytes));
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(command.submittedFence == 3);
#endif
}

void pair(Device d)
{
    auto fence = [d newFence];
    auto a = filled(d,0x77), b = filled(d,0x66), out = filled(d,0);
    auto q1 = [d newCommandQueue], q2 = [d newCommandQueue];
    auto p = [q1 commandBuffer], c = [q2 commandBuffer];
    blit(p,a,b,nil,fence);
    blit(c,b,out,fence,nil);
    [p commit];
    [p waitUntilScheduled];
    [c commit];
    done(c);
    done(p);
    CHECK(!std::memcmp(a.contents,out.contents,bytes));
}

#ifndef XMETAL_APPLE_REFERENCE
struct Fixture {
    TimelineChannel *wire;
    std::shared_ptr<Session> session;
    Device d;
    explicit Fixture(TimelineChannel::Fault fault = TimelineChannel::None, uint64_t aperture = 0)
    {
        auto test = std::make_unique<TimelineChannel>(fault);
        wire = test.get();
        if (aperture) wire->host.device.va_size = aperture;
        CHECK(!Session::open(std::move(test),session));
        d = [[xMetalDevice alloc] initWithSession:session];
        CHECK(d);
    }
    Command command() const { return [[d newCommandQueue] commandBuffer]; }
};

void failed(Command command)
{
    [command waitUntilCompleted];
    CHECK(command.status == MTLCommandBufferStatusError && command.error && !command.submittedFence);
}

void sameCommand()
{
    Fixture f;
    auto d = f.d;
    auto a = filled(d,0x1f), b = filled(d,0x30), c = filled(d,0x45), output = filled(d,0);
    auto fence = [d newFence];
    auto command = f.command();
    blit(command,a,b,nil,fence);
    blit(command,b,c,fence,fence);
    blit(command,c,output,fence,nil);
    [command commit];
    f.wire->await(1,1);
    CHECK(f.wire->snapshot().submissions == 1 && !command.submittedFence);
    CHECK(*static_cast<uint8_t *>(b.contents) == 0x30 && *static_cast<uint8_t *>(c.contents) == 0x45);
    CHECK([d newBufferWithLength:64 options:0]);
    f.wire->allow(1);
    f.wire->await(2,2);
    CHECK(f.wire->snapshot().submissions == 2 && !command.submittedFence);
    CHECK(!std::memcmp(a.contents,b.contents,bytes) && *static_cast<uint8_t *>(c.contents) == 0x45);
    f.wire->allow(1);
    f.wire->await(3,3);
    CHECK(command.submittedFence == 3 && !std::memcmp(b.contents,c.contents,bytes));
    CHECK(!*static_cast<uint8_t *>(output.contents));
    f.wire->allow(1);
    done(command);
    CHECK(!std::memcmp(output.contents,a.contents,bytes));
}

void repeatedWait()
{
    Fixture f;
    auto d = f.d;
    auto a = filled(d,0xab), b = filled(d,0xcd), c = filled(d,0x67), out = filled(d,0x98);
    auto fence = [d newFence];
    auto command = f.command();
    blit(command,a,b,nil,fence);
    blit(command,b,c,fence,nil);
    blit(command,c,out,fence,nil);
    f.wire->allow(2);
    [command commit];
    done(command);
    CHECK(!std::memcmp(a.contents,out.contents,bytes));
    CHECK(command.submittedFence == 2 && f.wire->snapshot().waits == 2);
}

void independent()
{
    Fixture f;
    auto d = f.d;
    auto a = filled(d,0x71), b = filled(d,0x30), c = filled(d,0x45), e = filled(d,0x01);
    auto v = filled(d,0x55), w = filled(d,0x32), x = filled(d,0x22), y = filled(d,0x13);
    auto fence = [d newFence], next = [d newFence];
    auto producer = f.command();
    auto q = [d newCommandQueue];
    auto consumer = [q commandBuffer], behind = [q commandBuffer];
    auto alternate = f.command(), free = f.command();
    // The consumer does not use either producer BO. Only the explicit
    // fence orders these jobs. The next update observes this exact reader.
    blit(producer,a,b,nil,fence);
    blit(consumer,c,e,fence,next);
    blit(behind,x,y,nil,nil);
    blit(alternate,x,v,next,fence);
    blit(free,v,w,nil,nil);
    auto release = dispatch_semaphore_create(0);
    [producer addCompletedHandler:^(Command) {
        CHECK(!dispatch_semaphore_wait(release,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    }];
    [producer commit];
    f.wire->await(1,1);
    [consumer commit];
    [behind commit];
    [alternate commit];
    [free commit];
    [free waitUntilScheduled];
    CHECK(free.submittedFence == 2 && f.wire->snapshot().submissions == 2);
    CHECK(!consumer.submittedFence && !behind.submittedFence && !alternate.submittedFence);
    f.wire->allow(5);
    done(consumer);
    done(behind);
    done(alternate);
    CHECK(consumer.submittedFence == 3 && behind.submittedFence > 3 && alternate.submittedFence > 3);
    dispatch_semaphore_signal(release);
    done(producer);
    done(free);
    CHECK(!std::memcmp(a.contents,b.contents,bytes) && !std::memcmp(c.contents,e.contents,bytes));
    CHECK(*static_cast<uint8_t *>(w.contents) == 0x55);
}

void invalid()
{
    Fixture f, peer;
    auto d = f.d;
    auto a = filled(d,1), b = filled(d,2);
    auto first = [d newFence];
    auto wrong = f.command(), uninitialized = f.command(), illegal = f.command(), dependent = f.command();
    blit(wrong,a,b,nil,[peer.d newFence]);
    blit(uninitialized,a,b,first,nil);
    auto e = [illegal blitCommandEncoder];
    [e updateFence:first];
    [e waitForFence:first];
    [e copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:64];
    [e endEncoding];
    blit(dependent,a,b,first,nil);
    for (Command command in @[wrong,uninitialized,illegal,dependent]) [command commit];
    for (Command command in @[wrong,uninitialized,illegal,dependent]) failed(command);
    auto q = [d newCommandQueue];
    auto borrowed = [q commandBufferWithUnretainedReferences];
    @autoreleasepool {
        blit(borrowed,a,b,nil,[d newFence]);
    }
    [borrowed commit];
    failed(borrowed);
    CHECK(!f.wire->snapshot().submissions && *static_cast<uint8_t *>(b.contents) == 2);
    // A fresh update can recover from a failed predecessor. A reader cannot.
    auto valid = f.command(), after = f.command();
    blit(valid,a,b,nil,first);
    blit(after,b,a,first,nil);
    f.wire->allow(2);
    [valid commit];
    [after commit];
    done(valid);
    done(after);
    CHECK(after.submittedFence == 2);
}

void failures()
{
    // One staging page remains. The second IB cannot be allocated. Reject
    // the whole CB before submitting the first otherwise-valid segment.
    Fixture small(TimelineChannel::None,4*4096);
    auto x = filled(small.d,1), y = filled(small.d,2), z = filled(small.d,3);
    auto key = [small.d newFence];
    auto full = small.command();
    blit(full,x,y,nil,key);
    blit(full,y,z,key,nil);
    [full commit];
    failed(full);
    CHECK(!small.wire->snapshot().submissions && *static_cast<uint8_t *>(y.contents) == 2);

    Fixture timeout(TimelineChannel::Timeout);
    auto a = filled(timeout.d,4), b = filled(timeout.d,5), c = filled(timeout.d,6);
    auto fence = [timeout.d newFence];
    auto producer = timeout.command(), consumer = timeout.command();
    blit(producer,a,b,nil,fence);
    blit(producer,b,c,fence,nil);
    blit(consumer,b,a,fence,nil);
    timeout.wire->allow(1);
    [producer commit];
    [consumer commit];
    failed(producer);
    failed(consumer);
    CHECK(timeout.wire->snapshot().submissions == 1 && timeout.wire->snapshot().waits == 1);
}
#endif
// Optional second check with the SDK builds of increment.metal + draw.metal.
void engines(const char *path)
{
#ifdef XMETAL_APPLE_REFERENCE
    auto d = MTLCreateSystemDefaultDevice();
#else
    Fixture f;
    auto d = f.d;
#endif
    auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    CHECK(d && data.length);
    auto archive = dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    auto library = [d newLibraryWithData:archive error:&error];
    CHECK(library && !error);
    auto kernel = [d newComputePipelineStateWithFunction:[library newFunctionWithName:@"increment"] error:&error];
    CHECK(kernel && !error);
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget;
    auto target = [d newTextureWithDescriptor:td];
    CHECK(target);
#ifdef XMETAL_APPLE_REFERENCE
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = td.pixelFormat;
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
#else
    auto pd = [xMetalRenderPipelineDescriptor new];
    pd.colorPixelFormat = td.pixelFormat;
    auto pass = [xMetalRenderPassDescriptor new];
    pass.colorTexture = target;
    pass.loadAction = MTLLoadActionLoad;
    pass.storeAction = MTLStoreActionStore;
    pass.executionMode = xMetalRenderModeSysmem;
#endif
    pd.vertexFunction = [library newFunctionWithName:@"passVertex"];
    pd.fragmentFunction = [library newFunctionWithName:@"passFragment"];
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    for (unsigned slot = 0; slot < 2; ++slot) {
        layout.attributes[slot].format = MTLVertexFormatFloat4;
        layout.attributes[slot].offset = slot*16;
        layout.attributes[slot].bufferIndex = 0;
    }
    layout.layouts[0].stride = 32;
    pd.vertexDescriptor = layout;
    auto graphics = [d newRenderPipelineStateWithDescriptor:pd error:&error];
    CHECK(graphics && !error);
    auto vertex = filled(d,0);
    constexpr float triangle[24] = {-1,-1,0,1, 1,0,1,1, 3,-1,0,1, 1,0,1,1, -1,3,0,1, 1,0,1,1};
    std::memcpy(vertex.contents,triangle,sizeof(triangle));
    auto staging = filled(d,0), a = filled(d,0), b = filled(d,0), result = filled(d,0), image = filled(d,0);
    auto words = static_cast<uint32_t *>(staging.contents);
    for (unsigned i = 0; i < bytes/4; ++i) words[i] = i*13;
#ifndef XMETAL_APPLE_REFERENCE
    const auto *cs = kernel.program, *vs = graphics.vertex, *fs = graphics.fragment;
    CHECK(cs && vs && fs);
    // Inspect the actual launch register and program pages. The host
    // transport never fabricates a shader result or executes it on the CPU.
    f.wire->inspect = [=](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
        auto check = [&](uint32_t reg, const xmetal::air::Shader *shader) {
            auto &program = host.program(ib,reg);
            const auto &binary = shader->binary();
            CHECK(binary.code_bytes && program.bytes >= binary.code_bytes);
            CHECK(!std::memcmp(binary.code,program.data,binary.code_bytes));
        };
        if (host.events.waits == 2) check(0xa9b3,cs);
        else if (host.events.waits == 4) { check(0xa81b,vs); check(0xa982,fs); }
        else host.replay(ib);
    };
    f.wire->allow(5);
#endif
    auto fence = [d newFence];
    auto queue = [d newCommandQueue];
    auto command = [queue commandBuffer];
    blit(command,staging,a,nil,fence);
    auto compute = [command computeCommandEncoder];
    [compute waitForFence:fence];
    [compute setComputePipelineState:kernel];
    [compute setBuffer:a offset:0 atIndex:0];
    [compute setBuffer:b offset:0 atIndex:1];
    [compute dispatchThreadgroups:MTLSizeMake(16,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [compute updateFence:fence];
    [compute endEncoding];
    blit(command,b,result,fence,fence);
    auto render = [command renderCommandEncoderWithDescriptor:pass];
    CHECK(compute && render);
    [render waitForFence:fence beforeStages:MTLRenderStageVertex];
    [render setRenderPipelineState:graphics];
    [render setVertexBuffer:vertex offset:0 atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render updateFence:fence afterStages:MTLRenderStageFragment];
    [render endEncoding];
    auto read = [command blitCommandEncoder];
    [read waitForFence:fence];
    [read copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(64,16,1) toBuffer:image destinationOffset:0
   destinationBytesPerRow:256 destinationBytesPerImage:0];
    [read endEncoding];
    [command commit];
    done(command);
#ifdef XMETAL_APPLE_REFERENCE
    for (unsigned i = 0; i < bytes/4; ++i) {
        CHECK(static_cast<uint32_t *>(result.contents)[i] == words[i]+7);
        CHECK(static_cast<uint32_t *>(image.contents)[i] == 0xffff00ff);
    }
    std::puts("PASS Metal reference, 5 encoders, 1024 compute results and 1024 BGRA pixels");
#else
    CHECK(command.submittedFence == 5 && f.wire->snapshot().waits == 5);
    CHECK(!std::memcmp(staging.contents,a.contents,bytes));
    std::puts("PASS five ordered native submissions and three matching A840 program images");
#endif
}
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        CHECK(argc == 1 || argc == 2);
        if (argc == 2) engines(argv[1]);
#ifdef XMETAL_APPLE_REFERENCE
        auto d = MTLCreateSystemDefaultDevice();
        chain(d);
        pair(d);
        std::puts("PASS Metal fence reference, three encoders and two queues, 8192 bytes");
#else
        for (unsigned i = 0; i < 2; ++i) {
            Fixture f;
            f.wire->allow(i ? 2 : 3);
            if (i) pair(f.d);
            else chain(f.d);
            CHECK(f.wire->snapshot().waits == (i ? 2u : 3u));
        }
        sameCommand();
        repeatedWait();
        independent();
        invalid();
        failures();
        std::puts("PASS ordered native Metal fence versions, 3 segments, 5 queues, rollback and timeout");
#endif
    }
}
