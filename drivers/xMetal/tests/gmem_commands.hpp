// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
namespace gmem {
inline void run(NSString *dir)
{
    Events events;
    @autoreleasepool {
        Inspect *capture;
        auto d = open(events,capture,true);
        auto q = [d newCommandQueue];
        constexpr auto fmt = MTLPixelFormatBGRA8Unorm;
        auto primary = texture(d,fmt,1272,2772);
        auto other = texture(d,MTLPixelFormatRGBA8Unorm,1272,2772);
        auto desc = pipeline(library(d,dir),fmt,@"passVertex",@"passFragment");
        auto state = [d newRenderPipelineStateWithDescriptor:desc error:nullptr];
        auto vertices = [d newBufferWithLength:96 options:0];
        CHECK(q && primary && other && vertices && state);
        auto inspect = [&](xMetalCommandBuffer *cmd) {
            a8xx_test::PassTrace t;
            capture->tiles = &t;
            finish(cmd,true);
            CHECK(!capture->tiles);
            return t;
        };
        for (unsigned i = 0; i < 4; ++i) @autoreleasepool {
            auto cmd = (i & 1) ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
            auto p = pass(primary);
            p.executionMode = xMetalRenderModeGmem;
            p.loadAction = i == 0 ? MTLLoadActionLoad : i == 1 ? MTLLoadActionDontCare : MTLLoadActionClear;
            p.storeAction = i == 1 ? MTLStoreActionDontCare : MTLStoreActionStore;
            p.clearColor = MTLClearColorMake(0.0,0.5,1.0,1.0);
            if (i == 3) p.renderArea = MTLRegionMake2D(16,1536,256,8);
            auto e = [cmd renderCommandEncoderWithDescriptor:p];
            CHECK(e);
            p.clearColor = MTLClearColorMake(0,0,0,0);
            p.loadAction = MTLLoadActionLoad;
            p.colorTexture = other;
            if (i < 3) {
                [e setRenderPipelineState:state];
                [e setVertexBuffer:vertices offset:0 atIndex:0];
                for (unsigned j = 0; j < 3; ++j) {
                    const MTLScissorRect rect{j * 16, j * 8, 64, 32};
                    [e setScissorRect:rect];
                    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
            }
            [e endEncoding];
            auto t = inspect(cmd);
            CHECK(t.starts == 1 && t.jumps == unsigned(i < 3) && t.loads == unsigned(i == 0));
            CHECK(t.clears == unsigned(i >= 2) && t.stores == unsigned(i != 1) && !t.compressed);
            if (i >= 2) CHECK(t.colors.at(0) == 0xffff8000);
            if (i == 3) CHECK(t.topLeft.at(0) == ((1536u<<16)|16) && t.storeLimits.at(0) == ((1543u<<16)|271));
        }
        // SDK descriptor, independently cleared attachments. The second
        // target has a visible result, the first is completely discarded.
        @autoreleasepool {
            auto cmd = [q commandBufferWithUnretainedReferences];
            auto p = [MTLRenderPassDescriptor renderPassDescriptor];
            p.colorAttachments[0].loadAction = MTLLoadActionClear;
            p.colorAttachments[0].storeAction = MTLStoreActionDontCare;
            p.colorAttachments[1].loadAction = MTLLoadActionClear;
            p.colorAttachments[1].storeAction = MTLStoreActionStore;
            p.colorAttachments[1].clearColor = MTLClearColorMake(1,0,0,1);
            auto e = [cmd renderCommandEncoderWithDescriptor:p colorTexture:primary secondaryTexture:other];
            CHECK(e);
            p.colorAttachments[1].storeAction = MTLStoreActionDontCare;
            [e endEncoding];
            auto t = inspect(cmd);
            CHECK(t.starts == 2 && !t.loads && !t.jumps && t.clears == 2 && t.stores == 2);
            for (auto c : t.colors) CHECK(c == 0xff0000ff);
        }
        @autoreleasepool {
            const unsigned maps = events.maps;
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                       width:1272 height:2772 mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget;
            td.allowGPUOptimizedContents = YES;
            auto image = [d newTextureWithDescriptor:td];
            CHECK(image && !image.buffer && image.storageMode == MTLStorageModePrivate);
            CHECK(image.allocatedSize == 14344192 && !image.backing->contents() && events.maps == maps);
            const auto va = image.backing->gpuAddress();
            unsigned match = 0;
            for (const auto &[_, bo] : capture->host.bos) if (bo.va == va) {
                CHECK(!bo.leased && !bo.mapped && bo.permissions == 3);
                ++match;
            }
            CHECK(match == 1);
            for (unsigned i = 0; i < 3; ++i) @autoreleasepool {
                auto cmd = i ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
                auto p = pass(image);
                if (!i) p.loadAction = MTLLoadActionClear;
                if (i == 1) p.executionMode = xMetalRenderModeGmemCompressed;
                if (i == 2) p.executionMode = xMetalRenderModeSysmem;
                auto e = [cmd renderCommandEncoderWithDescriptor:p];
                if (i == 2) { CHECK(!e); finish(cmd,false); continue; }
                CHECK(e);
                [e setRenderPipelineState:state];
                [e setVertexBuffer:vertices offset:0 atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
                auto t = inspect(cmd);
                CHECK(t.jumps == 1 && t.loads == i && t.clears == 1-i && t.stores == 1);
                CHECK(t.compressed == 1+i);
            }
            for (unsigned i = 0; i < 3; ++i) @autoreleasepool {
                auto cmd = i ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
                auto b = [cmd blitCommandEncoder];
                if (!i) [b copyFromTexture:image toTexture:primary];
                else if (i == 1) [b copyFromTexture:primary toTexture:image];
                else [b copyFromTexture:image toTexture:other];
                [b endEncoding];
                if (i == 2) { finish(cmd,false); continue; }
                auto t = inspect(cmd);
                CHECK(!t.jumps && t.loads == 1 && !t.clears && t.stores == 1 && t.compressed == 1);
            }
            td.allowGPUOptimizedContents = NO;
            CHECK(![d newTextureWithDescriptor:td]);
        }
        for (unsigned i = 0; i < 8; ++i) @autoreleasepool {
            auto cmd = [q commandBuffer];
            auto p = pass(primary);
            if (i == 0) p.renderArea = MTLRegionMake2D(1,0,16,8);
            if (i == 1) p.renderArea = MTLRegionMake2D(0,0,15,8);
            if (i == 2) p.renderArea = MTLRegionMake2D(0,0,16,15);
            if (i == 3) p.renderArea = MTLRegionMake2D(0,0,1280,2772);
            if (i == 4) p.executionMode = xMetalRenderModeGmemCompressed;
            if (i == 5) {
                p.loadAction = MTLLoadActionClear;
                p.clearColor = MTLClearColorMake(__builtin_nan(""),0,0,1);
            }
            if (i == 6) {
                p.executionMode = xMetalRenderModeSysmem;
                p.renderArea = MTLRegionMake2D(0,0,16,8);
            }
            if (i == 7) {
                auto e = [cmd renderCommandEncoderWithDescriptor:p];
                CHECK(e);
                const MTLScissorRect outside{1,1,NSUIntegerMax,8};
                [e setScissorRect:outside];
                [e endEncoding];
            } else CHECK(![cmd renderCommandEncoderWithDescriptor:p]);
            finish(cmd,false);
        }
    }
    CHECK(events.submissions == 9 && events.waits == 9 && events.closes == 1);
    std::puts("PASS Metal GMEM draws, stored clear without a draw, 2-target SDK snapshot, private UBWC without a CPU mapping");
}
} // namespace gmem
