// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "WallpaperPixels.hpp"
#include <stdexcept>
#include <time.h>

#define CHECK(condition) do { if (!(condition)) throw std::runtime_error(#condition); } while (0)

namespace wallpaper {
inline uint64_t submit(xMetalCommandBuffer *cmd)
{
    CHECK(cmd);
    auto done=dispatch_semaphore_create(0);
    [cmd addCompletedHandler:^(xMetalCommandBuffer *) { dispatch_semaphore_signal(done); }];
    [cmd commit];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
    if (cmd.error) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    return cmd.submittedFence;
}

inline void copy(xMetalCommandQueue *queue,xMetalTexture *source,xMetalTexture *dest)
{
    auto cmd=[queue commandBuffer];
    auto blit=[cmd blitCommandEncoder];
    CHECK(blit);
    [blit copyFromTexture:source toTexture:dest];
    [blit endEncoding];
    submit(cmd);
}

struct Target {
    xMetalTexture *stage=nil, *color=nil;
    Pixels baseline;

    void prepare(xMetalDevice *device,xMetalCommandQueue *queue,xMetalTexture *target)
    {
        color=target;
        stage=color;
        if (color.storageMode==MTLStorageModePrivate) {
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                       width:width height:height mipmapped:NO];
            desc.storageMode=MTLStorageModeShared;
            desc.usage=MTLTextureUsageRenderTarget;
            stage=[device newTextureWithDescriptor:desc];
            CHECK(stage);
        }
        fill(stage,untouched);
        if (stage!=color) copy(queue,stage,color);
    }

    unsigned inspect(xMetalCommandQueue *queue,xMetalRenderMode mode,const Fixture *probe,unsigned frame)
    {
        if (stage!=color) copy(queue,color,stage);
        auto pixels=read(stage);
        auto changed=summary(pixels);
        if (probe) CHECK(changed==count && matches(pixels,*probe,frame));
        if (mode==xMetalRenderModeSysmem) baseline=std::move(pixels);
        else CHECK(pixels==baseline);
        color=stage=nil;
        return changed;
    }
};
} // namespace wallpaper
