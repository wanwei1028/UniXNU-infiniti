// SPDX-License-Identifier: BSD-2-Clause-Patent
// Independent Apple reference or direct device readback. The test initializes
// input data and a distinct destination. Only the GPU can produce a passing
// destination. No framebuffer or system-owned surfaces are imported here.
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Queue = id<MTLCommandQueue>;
#else
#import "xMetalRender.h"
#import "xMetalIOSurface.h"
#import "System/LibraryFiles.h"
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Queue = xMetalCommandQueue *;
#endif
#include <cstdio>
#include <cstring>
#include <vector>

namespace {
bool copyFrame(Device d, Library lib, Queue queue, unsigned width, unsigned height,
               MTLPixelFormat fmt, NSString *vertex, NSString *fragment,
               unsigned textureSlot, unsigned levelSlot, bool immediate)
{
    auto v = [lib newFunctionWithName:vertex];
    auto f = [lib newFunctionWithName:fragment];
    if (!v || !f) return false;
    NSError *error = nil;
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = fmt;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction = v;
    pd.fragmentFunction = f;
    auto state = [d newRenderPipelineStateWithDescriptor:pd error:&error];
#else
    auto state = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr, "Pipeline %s failed, code %ld\n", fragment.UTF8String, long(error.code));
        return false;
    }
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:width height:height mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto source = [d newTextureWithDescriptor:td];
    td.usage = MTLTextureUsageRenderTarget;
    auto target = [d newTextureWithDescriptor:td];
    if (!source || !target || source == target) return false;
    const size_t pitch = ((width * 4 + 63u) & ~63u) + 64;
    const size_t size = pitch * height;
    constexpr size_t margin = 256;
    std::vector<uint8_t> data(size + 2 * margin, 0xb5);
    std::vector<uint8_t> read(size + 2 * margin, 0x4a);
    for (unsigned y = 0; y < height; ++y)
        for (unsigned x = 0; x < width; ++x)
            for (unsigned c = 0; c < 4; ++c)
                data[margin + y*pitch + x*4 + c] =
                    uint8_t((x * 137 + y * 41 + c * 53) ^ (y >> 5) ^ (x >> 7));
    const auto region = MTLRegionMake2D(0,0,width,height);
    [source replaceRegion:region mipmapLevel:0 withBytes:data.data()+margin bytesPerRow:pitch];
    [target replaceRegion:region mipmapLevel:0 withBytes:read.data()+margin bytesPerRow:pitch];
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto cmd = [queue commandBuffer];
#ifdef XMETAL_APPLE_REFERENCE
    pass.colorAttachments[0].texture = target;
    auto encoder = [cmd renderCommandEncoderWithDescriptor:pass];
#else
    auto encoder = [cmd renderCommandEncoderWithDescriptor:pass colorTexture:target];
#endif
    if (!cmd || !encoder) return false;
    [encoder setRenderPipelineState:state];
    [encoder setFragmentTexture:source atIndex:textureSlot];
    uint32_t level = 0;
    if (immediate) {
        [encoder setFragmentBytes:&level length:sizeof(level) atIndex:levelSlot];
        level = 7;
    } else {
        auto buffer = [d newBufferWithBytes:&level length:sizeof(level) options:MTLResourceStorageModeShared];
        if (!buffer) { [encoder endEncoding]; return false; }
        [encoder setFragmentBuffer:buffer offset:0 atIndex:levelSlot];
    }
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) return false;
#ifndef XMETAL_APPLE_REFERENCE
    if (!cmd.submittedFence) return false;
#endif
    [target getBytes:read.data()+margin bytesPerRow:pitch fromRegion:region mipmapLevel:0];
    for (size_t i = 0; i < read.size(); ++i) {
        const bool pixel = i >= margin && i < margin+size && (i-margin)%pitch < width * 4;
        if (read[i] != (pixel ? data[i] : 0x4a)) {
            std::fprintf(stderr, "Mismatch at byte %zu for %s, %ux%u\n",i,fragment.UTF8String,width,height);
            return false;
        }
    }
    return true;
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 3) return 2;
    const bool stock = !std::strcmp(argv[1],"--verify-system-fragment");
    if (!stock && std::strcmp(argv[1],"--verify-fragment")) return 2;
    @autoreleasepool {
        NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
        // An iOS AIR library is never supplied to the macOS GPU.
        if (stock) return 2;
        Device d = MTLCreateSystemDefaultDevice();
        if (!d) return 3;
        std::printf("Apple reference on %s\n", d.name.UTF8String);
#else
        Device d = [xMetalDevice openWithError:&error];
        if (!d || error || d.chipID != 0x44050a31 || !d.registryID) return 3;
        std::printf("xMetal registryID=0x%llx\n", (unsigned long long)d.registryID);
#endif
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
        auto lib = [d newLibraryWithURL:url error:&error];
        auto queue = [d newCommandQueue];
        if (!lib || error || !queue) return 4;
        unsigned frames = 0;
        uint64_t pixels = 0;
        for (unsigned w : {1u, 65u, 1272u}) {
            const unsigned h = w == 1272 ? 2772 : w == 1 ? 1 : 19;
            for (auto fmt : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm})
                for (bool immediate : {true,false}) @autoreleasepool {
                    NSString *fs = stock ? @"read_surf_frag" : immediate ? @"texelAtPixel" : @"texelAtRebound";
                    const bool moved = !immediate && !stock;
                    if (!copyFrame(d, lib, queue, w, h, fmt, stock ? @"read_surf_vert" : @"canvas",
                                   fs, moved ? 23 : 0, moved ? 7 : 0, immediate)) return 5;
                    ++frames;
                    pixels += uint64_t(w)*h;
                }
        }
        std::printf("PASS %u fragment draws, %llu pixels, both byte orders, padded rows and guard bytes\n",
                    frames, (unsigned long long)pixels);
    }
}
