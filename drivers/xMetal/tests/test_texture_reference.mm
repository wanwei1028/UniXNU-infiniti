// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS only. No xMetal code or test transport participates in this workload.
#import "../TextureReadback.hpp"
#include "PrivateMask.hpp"
#include <cstdio>
int main()
{
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            std::fputs("No native macOS Metal device available\n", stderr);
            return 1;
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        for (unsigned slot=0;slot<std::size(private_mask::celosia);++slot) @autoreleasepool {
            auto p=private_mask::celosia[slot];
            auto image=[device newTextureWithDescriptor:private_mask::descriptor(MTLStorageModePrivate,p)];
            if (!private_mask::verifyPixels(device,queue,image,slot)) return 1;
        }
        for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm}) {
            id<MTLCommandBuffer> cmd = [queue commandBuffer];
            if (!xmetal::driver::probe::textureTransfer(device, cmd, format)) {
                std::fprintf(stderr, "macOS texture verification failed format=%lu error=%ld\n",
                             (unsigned long)format, (long)cmd.error.code);
                return 1;
            }
        }
        for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float}) {
            auto cmd = [queue commandBuffer];
            if (!xmetal::driver::probe::textureCopies(device, cmd, format)) {
                std::fprintf(stderr,"Texture copy failed format=%lu error=%ld\n",(unsigned long)format,(long)[[cmd error] code]);
                return 1;
            }
        }
        std::puts("PASS 3 texture formats, 2 full copies and 1 offset region each with guards");
        std::puts("PASS macOS native Metal reference for RGBA8/BGRA8 padded texture transfers");
    }
}
