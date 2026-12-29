// SPDX-License-Identifier: BSD-2-Clause-Patent
// Separate executable, linked only to the public macOS frameworks.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../System/DeviceContract.hpp"
#include <cstdio>
#include <cstdlib>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)

#include "SparseRegions.hpp"

int main()
{
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        CHECK(xmetal::driver::contract::complete(object_getClass(d), @protocol(MTLDevice)));
        checkSparseRegions(d);
        auto *pipeline = [MTLRenderPipelineDescriptor new];
        CHECK(pipeline.rasterSampleCount == 1 && [d supportsTextureSampleCount:pipeline.rasterSampleCount]);
        CHECK(pipeline.maxVertexAmplificationCount == 1 &&
              [d supportsVertexAmplificationCount:pipeline.maxVertexAmplificationCount]);
        auto *qd = [MTLCommandQueueDescriptor new];
        auto *bd = [MTLCommandBufferDescriptor new];
        CHECK(d && qd.maxCommandBufferCount == 64 && !qd.logState);
        CHECK(bd.retainedReferences && bd.errorOptions == MTLCommandBufferErrorOptionNone && !bd.logState);
        qd.maxCommandBufferCount = 1;
        auto q = [d newCommandQueueWithDescriptor:qd];
        for (unsigned i = 0; i < 2; ++i) @autoreleasepool {
            bd.retainedReferences = NO;
            auto cmd = i ? [q commandBufferWithDescriptor:bd] : [q commandBufferWithUnretainedReferences];
            bd.retainedReferences = YES;
            CHECK(cmd && !cmd.retainedReferences);
            auto storage = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
            CHECK(storage);
            auto enc = [cmd blitCommandEncoder];
            [enc fillBuffer:storage range:NSMakeRange(0, 256) value:35 + i];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
            for (unsigned j = 0; j < 256; ++j)
                CHECK(static_cast<const unsigned char *>(storage.contents)[j] == 35 + i);
        }
        auto first = [q commandBufferWithDescriptor:bd];
        CHECK(first && first.retainedReferences && first.errorOptions == MTLCommandBufferErrorOptionNone);
        auto entered = dispatch_semaphore_create(0), ready = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            @autoreleasepool {
                dispatch_semaphore_signal(entered);
                auto next = [q commandBuffer];
                CHECK(next && next.commandQueue == q);
            }
            dispatch_semaphore_signal(ready);
        });
        CHECK(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        dispatch_block_t blocked = ^{
            CHECK(dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 50*NSEC_PER_MSEC)));
        };
        blocked();
        [first addScheduledHandler:^(id<MTLCommandBuffer> cmd) {
            CHECK(cmd.status == MTLCommandBufferStatusScheduled);
            blocked();
        }];
        [first addCompletedHandler:^(id<MTLCommandBuffer> cmd) {
            CHECK(cmd.status == MTLCommandBufferStatusCompleted);
            blocked();
        }];
        [first commit];
        [first waitUntilCompleted];
        CHECK(first.status == MTLCommandBufferStatusCompleted && !first.error);
        CHECK(!dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        std::puts("PASS macOS public queue defaults, both borrowed modes, back pressure through completion handlers");
    }
}
