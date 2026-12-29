// SPDX-License-Identifier: BSD-2-Clause-Patent
// Pass an iOS 27 metallib built from tests/extra/Gradients.metal.
// Both native compiler profiles may coexist for the same catalog entry.
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "../NativeTransformed.hpp"
#include "HostChannel.hpp"
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
using xmetal::air::Stage;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (const geometry::VertexLayout *)geometry;
@end

namespace {
auto standard(xMetalLibrary *lib)
{
    std::array<LiveProgram,2> pair;
    for (unsigned i = 0; i < pair.size(); ++i) {
        auto name = i ? "border32" : "panel32";
        auto stage = i ? Stage::Fragment : Stage::Vertex;
        pair[i] = lib.nativePrograms->get(stage, name, [&](ProgramSet &built) {
            std::string reason;
            built.primary = lib.catalog->compile(lib.device.chipID, name, stage, 0, reason);
            return bool(built.primary);
        });
        CHECK(pair[i] && !pair[i]->directGraphics);
    }
    return pair;
}

xMetalRenderPipelineDescriptor *descriptor(xMetalLibrary *lib, unsigned index)
{
    auto d = [xMetalRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"panel32"];
    d.fragmentFunction = [lib newFunctionWithName:@"border32"];
    d.colorPixelFormat = (index & 1) ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm;
    d.secondaryColorPixelFormat = (index & 1) ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    auto l = [MTLVertexDescriptor vertexDescriptor];
    l.attributes[0].format = MTLVertexFormatFloat4;
    l.attributes[1].format = MTLVertexFormatFloat2;
    l.attributes[1].offset = 16;
    l.attributes[3].format = MTLVertexFormatFloat4;
    l.attributes[3].offset = 24;
    l.layouts[0].stride = 40 + index * 8;
    d.vertexDescriptor = l;
    return d;
}

void check(NSData *data, bool first)
{
    Events events;
    @autoreleasepool {
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto storage = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto lib = [device newLibraryWithData:storage error:nullptr];
        CHECK(lib);
        std::array<LiveProgram,2> other;
        if (first) other = standard(lib);
        auto pipeline = [device newRenderPipelineStateWithDescriptor:descriptor(lib,0) error:nullptr];
        BorrowedResources::Programs direct;
        CHECK([pipeline pinPrograms:direct] && direct.size() == 2);
        if (!first) other = standard(lib);
        for (unsigned i = 0; i < 2; ++i) {
            CHECK(direct[i] && direct[i]->directGraphics);
            CHECK(other[i] && !other[i]->directGraphics && direct[i] != other[i]);
        }
        CHECK(events.allocations == 2 && !events.submissions);
        auto baseline = &direct;
        dispatch_apply(32, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^(size_t i) {
            @autoreleasepool {
                auto d = descriptor(lib, unsigned(i));
                NSError *error = nil;
                auto s = [device newRenderPipelineStateWithDescriptor:d error:&error];
                CHECK(s && !error && s.colorPixelFormat == d.colorPixelFormat);
                CHECK(s.secondaryColorPixelFormat == d.secondaryColorPixelFormat);
                CHECK(s.geometry && s.geometry->attributes[0].stride == 40 + i * 8);
                BorrowedResources::Programs current;
                CHECK([s pinPrograms:current] && current == *baseline);
                // Both profiles are already live. Subset color bindings reuse the
                // cached shader, while a cache hit must never skip fresh vertex
                // and target format validation.
                xMetalRenderPipelineDescriptor *subset = [d copy];
                subset.secondaryColorPixelFormat = MTLPixelFormatInvalid;
                auto sub = [device newRenderPipelineStateWithDescriptor:subset error:&error];
                BorrowedResources::Programs subPrograms;
                CHECK(sub && !error && [sub pinPrograms:subPrograms] && subPrograms == *baseline);
                xMetalRenderPipelineDescriptor *bad = [d copy];
                bad.colorPixelFormat = MTLPixelFormatR16Uint;
                CHECK(![device newRenderPipelineStateWithDescriptor:bad error:&error] && error);
                error = nil;
                d.vertexDescriptor.attributes[1].format = MTLVertexFormatFloat4;
                CHECK(![device newRenderPipelineStateWithDescriptor:d error:&error] && error);
                CHECK(s.geometry->attributes[0].stride == 40 + i * 8);
            }
        });
        CHECK(standard(lib) == other);
        CHECK(events.allocations == 2 && !events.submissions && !events.frees);
    }
    CHECK(events.frees == 2 && events.closes == 1);
}
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 2);
        auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        check(data,true);
        check(data,false);
        std::puts("PASS two native cache orders, 64 layouts, 128 invalid PSOs, 2 uploads per device");
    }
    return 0;
}
