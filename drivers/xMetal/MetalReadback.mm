// SPDX-License-Identifier: BSD-2-Clause-Patent
// Explicit opt-in test of the native Objective-C command path.
#import "xMetal.h"
#import "TextureReadback.hpp"
#include <cstdio>
#include <cstring>

int main(int argc, char **argv)
{
    @autoreleasepool {
        const bool fill = argc == 2 && !std::strcmp(argv[1], "--fill");
        const bool texture = argc == 2 && !std::strcmp(argv[1], "--texture");
        if (!fill && !texture && (argc != 2 || std::strcmp(argv[1], "--copy"))) {
            std::fprintf(stderr, "usage: xMetal-blit --copy|--fill|--texture\n");
            return 2;
        }
        NSError *error = nil;
        xMetalDevice *device = [xMetalDevice openWithError:&error];
        if (!device) {
            std::fprintf(stderr, "xMetal open failed 0x%08x\n", unsigned(error.code));
            return 1;
        }
        if (texture) {
            xMetalCommandQueue *queue = [device newCommandQueue];
            for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm}) {
                xMetalCommandBuffer *cmd = queue.commandBuffer;
                const bool ok = xmetal::driver::probe::textureTransfer(device, cmd, format);
                std::printf("xMetal chip=%#x format=%lu fence=%llu status=%lu error=%ld verified=%d\n",
                    unsigned(device.chipID), (unsigned long)format, cmd.submittedFence,
                    (unsigned long)cmd.status, (long)cmd.error.code, int(ok && cmd.submittedFence));
                if (!ok || !cmd.submittedFence) return 1;
            }
            for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float}) {
                auto cmd = [queue commandBuffer];
                if (!xmetal::driver::probe::textureCopies(device, cmd, format) || !cmd.submittedFence) {
                    std::fprintf(stderr,"Texture copy failed format=%lu error=%ld\n",(unsigned long)format,(long)[[cmd error] code]);
                    return 1;
                }
            }
            std::puts("PASS 3 texture formats, 2 full copies and 1 offset region each with guards");
            std::puts("xMetal verified A840 RGBA8/BGRA8 uploads, subregions and guarded readback");
            return 0;
        }
        constexpr size_t maxWords = 2051;
        const size_t n = fill ? maxWords : 1024;
        const size_t bytes = n * sizeof(uint32_t);
        uint32_t source[maxWords], expected[maxWords];
        for (uint32_t i = 0; i < n; i++) source[i] = i * 2654435761u + 0x2115u;
        xMetalBuffer *a = [device newBufferWithBytes:source length:bytes
                                           options:MTLResourceStorageModeShared];
        xMetalBuffer *b = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        if (!a || !b) {
            std::fputs("xMetal shared allocation failed\n", stderr);
            return 1;
        }
        std::memset(expected, 0x5a, bytes);
        std::memcpy(b.contents, expected, bytes);
        xMetalCommandQueue *queue = [device newCommandQueue];
        xMetalCommandBuffer *command = [queue commandBuffer];
        xMetalBlitCommandEncoder *blit = [command blitCommandEncoder];
        if (fill) {
            // Preserve guard words around a 2-page plus 1-word payload.
            [blit fillBuffer:a range:NSMakeRange(4, bytes - 8) value:0x9b];
            [blit copyFromBuffer:a sourceOffset:4 toBuffer:b destinationOffset:4 size:bytes - 8];
            [blit fillBuffer:a range:NSMakeRange(4092, 8) value:0x23];
        } else {
            [blit copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:bytes];
        }
        [blit endEncoding];
        if (std::memcmp(a.contents, source, bytes) || std::memcmp(b.contents, expected, bytes)) {
            std::fputs("xMetal destination changed before commit\n", stderr);
            return 1;
        }
        if (fill) {
            std::memset(source + 1, 0x9b, bytes - 8);
            std::memset(expected + 1, 0x9b, bytes - 8);
            source[1023] = source[1024] = 0x23232323;
        } else {
            std::memcpy(expected, source, bytes);
        }
        __block int scheduled = 0, completed = 0;
        [command addScheduledHandler:^(xMetalCommandBuffer *c) {
            if (c.submittedFence) ++scheduled;
        }];
        [command addCompletedHandler:^(xMetalCommandBuffer *c) {
            if (c.status == MTLCommandBufferStatusCompleted && !c.error) ++completed;
        }];
        [command commit];
        [command waitUntilCompleted];
        std::printf("xMetal chip=%#x fence=%llu status=%lu scheduled=%d completed=%d error=%ld\n",
            unsigned(device.chipID), command.submittedFence, (unsigned long)command.status,
            scheduled, completed, (long)command.error.code);
        if (!command.submittedFence || scheduled != 1 || completed != 1 ||
            std::memcmp(a.contents, source, bytes) || std::memcmp(b.contents, expected, bytes))
            return 1;
        std::puts(fill ? "xMetal verified A840 fill, dependent copy, overwrite and guard words"
                       : "xMetal verified 1024 dwords via the A840 blit encoder");
        return 0;
    }
}
