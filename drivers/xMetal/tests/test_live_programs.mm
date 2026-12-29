// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "HostChannel.hpp"
#include "xMetalAir.hpp"
#include <array>
#include <chrono>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air = xmetal::air;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (Testing)
- (const air::Shader *)program;
- (const air::Shader *)programForStorage:(air::TextureFormat)format;
@end
@interface xMetalRenderPipelineState (Testing)
- (const air::Shader *)vertex;
- (const air::Shader *)fragment;
@end

namespace {
xMetalDevice *openPeer(Events &events)
{
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::make_unique<HostChannel>(events),s));
    return [[xMetalDevice alloc] initWithSession:std::move(s)];
}
xMetalRenderPipelineDescriptor *descriptor(xMetalLibrary *lib)
{
    auto d=[xMetalRenderPipelineDescriptor new];
    d.vertexFunction=[lib newFunctionWithName:@"passVertex"];
    d.fragmentFunction=[lib newFunctionWithName:@"shadeTint"];
    auto layout=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0; i<2; i++) {
        layout.attributes[i].format=MTLVertexFormatFloat4;
        layout.attributes[i].offset=i*16;
        layout.attributes[i].bufferIndex=0;
    }
    layout.layouts[0].stride=32;
    d.vertexDescriptor=layout;
    d.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    return d;
}

struct Pipeline {
    xMetalComputePipelineState *plain, *image;
    xMetalRenderPipelineState *render;
    std::array<const air::Shader *,6> code() const
    {
        return {plain.program,image.program,[image programForStorage:air::TextureFormat::BGRA8Unorm],
                [image programForStorage:air::TextureFormat::RGBA32Float],render.vertex,render.fragment};
    }
};

Pipeline create(xMetalFunction *plain,xMetalFunction *image,xMetalRenderPipelineDescriptor *render)
{
    auto d = plain.device;
    auto a = [d newComputePipelineStateWithFunction:plain error:nullptr];
    auto b = [d newComputePipelineStateWithFunction:image error:nullptr];
    auto c = [d newRenderPipelineStateWithDescriptor:render error:nullptr];
    CHECK(a && b && c);
    return {a,b,c};
}
// Leave exactly enough address space for a complete pipeline. Reserve
// the tail with a user allocation to fail each program upload in turn.
void pressure(NSString *path, unsigned variants, unsigned freePages)
{
    Events events;
    auto host = std::make_unique<HostChannel>(events);
    auto &wire = *host;
    host->device.va_size = variants * 4096;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(host),session));
    @autoreleasepool {
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto lib = [device newLibraryWithFile:path error:nullptr];
        auto texture = [lib newFunctionWithName:@"copyPixels"];
        auto draw = descriptor(lib);
        auto create = [&](NSError **error) -> id {
            return variants == 3 ? (id)[device newComputePipelineStateWithFunction:texture error:error] :
                                   (id)[device newRenderPipelineStateWithDescriptor:draw error:error];
        };
        @autoreleasepool {
            auto held = [device newBufferWithLength:(variants-freePages)*4096 options:0];
            CHECK(held && device.currentAllocatedSize == held.allocatedSize);
            @autoreleasepool {
                NSError *error = nil;
                CHECK(!create(&error) && error);
            }
            CHECK(device.currentAllocatedSize == held.allocatedSize && events.frees == freePages);
            CHECK(events.allocations == freePages + 1 && wire.bos.size() == 1 && !events.submissions);
            CHECK(held.contents != nullptr);
        }
        CHECK(!device.currentAllocatedSize && wire.bos.empty());
        @autoreleasepool {
            NSError *error = nil;
            __attribute__((objc_precise_lifetime)) id live = create(&error);
            CHECK(live && !error && device.currentAllocatedSize == variants*4096);
            CHECK(session->close() == kIOReturnBusy && wire.bos.size() == variants);
            const auto count = events.allocations;
            for (auto &[handle, bo] : wire.bos)
                CHECK(handle && bo.permissions == 1 && !bo.leased && !bo.mapped && bo.bytes == 4096);
            for (unsigned i = 0; i < 4; ++i) CHECK(create(&error) && !error);
            CHECK(events.allocations == count && events.maps == events.unmaps);
        }
        CHECK(!device.currentAllocatedSize && wire.bos.empty());
    }
    CHECK(!session->close() && events.closes == 1 && !events.abandoned);
    CHECK(events.allocations == events.frees && events.maps == events.unmaps && !events.submissions);
}

void releaseError(NSString *path, bool view)
{
    Events events;
    auto peer = std::make_unique<HostChannel>(events);
    auto &wire = *peer;
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(peer),session));
    @autoreleasepool {
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto lib = [device newLibraryWithFile:path error:nullptr];
        auto f = [lib newFunctionWithName:@"increment"];
        wire.failUnmap = view;
        wire.failMethod = view ? 0 : NativeAdrenoMethodBoCpuUnmap;
        NSError *error = nil;
        CHECK(![device newComputePipelineStateWithFunction:f error:&error] && error);
        wire.failUnmap = false;
        wire.failMethod = 0;
        CHECK(![device newComputePipelineStateWithFunction:f error:&error] && error);
        CHECK(![device newBufferWithLength:4 options:0]);
        CHECK(device.currentAllocatedSize == 4096 && events.allocations == 1 && !events.frees);
    }
    CHECK(session->close() && events.closes == 1 && events.abandoned == 1);
    CHECK(events.maps == events.unmaps && !events.submissions && !session->allocatedSize());
}
} // namespace

int main(int argc, const char **argv)
{
    CHECK(argc==2);
    Events a, b;
    @autoreleasepool {
        auto device=openPeer(a);
        auto other=openPeer(b);
        NSString *path=[[NSString stringWithUTF8String:argv[1]] stringByAppendingPathComponent:@"matrix.metallib"];
        for (unsigned variants : {2u, 3u})
            for (unsigned remaining = 0; remaining < variants; ++remaining)
                pressure(path,variants,remaining);
        for (bool view : {false,true}) releaseError(path,view);
        std::puts("PASS 5 pipeline upload rollbacks and retries, 2 release failures isolated");
        auto lib=[device newLibraryWithFile:path error:nullptr];
        auto plain=[lib newFunctionWithName:@"increment"];
        auto image=[lib newFunctionWithName:@"copyPixels"];
        auto render=descriptor(lib);
        render.label = @"shared";
        auto live=create(plain,image,render);
        render.label = @"next";
        auto code=live.code();
        CHECK(a.allocations == 6 && a.maps == 6 && a.unmaps == 6 && !a.frees);
        CHECK(device.currentAllocatedSize == 6*4096);
        CHECK(live.plain.allocatedSize == 4096 && live.image.allocatedSize == 3*4096);
        CHECK(live.render.allocatedSize == 2*4096 && [live.render.label isEqual:@"shared"]);
        for (auto p:code) CHECK(p && p->binary().code && p->binary().code_bytes);
        CHECK(code[1]!=code[2] && code[1]!=code[3] && code[2]!=code[3]);
        unsigned shared=0;
        auto start=std::chrono::steady_clock::now();
        for (unsigned i=0;i<25;++i) @autoreleasepool {
            auto next=create(plain,image,render);
            CHECK(next.render.allocatedSize == live.render.allocatedSize && [next.render.label isEqual:@"next"]);
            CHECK(next.plain.allocatedSize == 4096 && next.image.allocatedSize == 3*4096);
            CHECK(device.currentAllocatedSize == 6*4096);
            CHECK(next.plain!=live.plain && next.image!=live.image && next.render!=live.render);
            shared+=next.code()==code;
        }
        auto elapsed=std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now()-start).count();
        std::printf("25 pipeline triplets, %lld us on this host, %u shared code sets, no GPU work\n",
                    (long long)elapsed,shared);
        std::fflush(stdout);
        CHECK(shared==25 && a.allocations == 6 && a.maps == 6 && a.unmaps == 6 && !a.frees);
        auto set = [(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        CHECK(set);
        for (unsigned i=0;i<25;++i) @autoreleasepool {
            auto p = create(plain,image,render);
            [set addAllocation:(id)p.plain];
            [set addAllocation:(id)p.image];
            [set addAllocation:(id)p.render];
        }
        [set commit];
        CHECK(set.allocationCount == 75 && set.allocatedSize == 6*4096);
        [set removeAllAllocations];
        [set commit];
        CHECK(!set.allocationCount && !set.allocatedSize);
        for (xMetalDevice *d in @[device,other]) @autoreleasepool {
            auto foreign=[d newLibraryWithFile:path error:nullptr];
            auto independent=create([foreign newFunctionWithName:@"increment"],
                                    [foreign newFunctionWithName:@"copyPixels"],descriptor(foreign));
            auto otherCode=independent.code();
            for (unsigned i=0;i<6;i++) CHECK(code[i]!=otherCode[i]);
        }
        // Simultaneous cold requests for one previously unseen library.
        auto cold=[device newLibraryWithFile:path error:nullptr];
        __strong xMetalComputePipelineState *parallel[32] = {};
        auto results=parallel;
        dispatch_apply(32, dispatch_get_global_queue(QOS_CLASS_DEFAULT,0), ^(size_t idx) {
            @autoreleasepool {
                auto f=[cold newFunctionWithName:@"increment"];
                results[idx]=[device newComputePipelineStateWithFunction:f error:nullptr];
                CHECK(results[idx].allocatedSize == 4096);
            }
        });
        CHECK(parallel[0].program && parallel[0].program!=code[0]);
        for (unsigned i=1;i<32;++i) CHECK(parallel[i].program==parallel[0].program);
        CHECK(a.allocations == 13 && a.frees == 6 && a.maps == a.unmaps);
        CHECK(device.currentAllocatedSize == 7*4096 && !other.currentAllocatedSize);
        CHECK(live.code() == code && parallel[31].program == parallel[0].program);
    }
    CHECK(a.closes==1 && b.closes==1 && !a.submissions && !b.submissions);
    CHECK(a.allocations == a.frees && b.allocations == b.frees && !a.abandoned && !b.abandoned);
}
