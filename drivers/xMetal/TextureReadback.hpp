// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <array>
#include <cstdint>
#include <cstring>

// A single diagnostic workload for the xMetal client and the macOS Metal
// reference test. Neither endpoint ever obtains a CPU pointer to the texture.
namespace xmetal::driver::probe {
template <class Device, class Command>
bool textureTransfer(Device device, Command command, MTLPixelFormat format)
{
    constexpr NSUInteger width = 17, height = 9, word = sizeof(uint32_t);
    auto *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                               width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageUnknown;
    desc.allowGPUOptimizedContents = NO;
    auto texture = [device newTextureWithDescriptor:desc];
    if (!texture || !command) return false;

    // Word offsets and pitches, deliberately different in all four copies.
    constexpr NSUInteger base = 2, bp = 20, patch = 193, pp = 9;
    constexpr NSUInteger full = 3, fp = 23, crop = 228, cp = 15;
    constexpr NSUInteger x = 3, y = 2, w = 7, h = 3;
    constexpr NSUInteger cx = 2, cy = 1, cw = 11, ch = 5;
    std::array<uint32_t, 240> input;
    std::array<uint32_t, 320> guard;
    for (size_t i = 0; i < input.size(); ++i) input[i] = 0x672d135bu + uint32_t(i) * 2654435761u;
    guard.fill(0xa55af00du);
    auto src = [device newBufferWithBytes:input.data() length:sizeof(input) options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithBytes:guard.data() length:sizeof(guard) options:MTLResourceStorageModeShared];
    if (!src || !dst) return false;
    auto b = [command blitCommandEncoder];
    if (!b) return false;
    const MTLSize size = MTLSizeMake(width, height, 1);
    const MTLOrigin zero = MTLOriginMake(0, 0, 0);
    [b copyFromBuffer:src sourceOffset:base * word sourceBytesPerRow:bp * word sourceBytesPerImage:0
           sourceSize:size toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    [b copyFromBuffer:src sourceOffset:patch * word sourceBytesPerRow:pp * word sourceBytesPerImage:0
           sourceSize:MTLSizeMake(w, h, 1) toTexture:texture destinationSlice:0 destinationLevel:0
    destinationOrigin:MTLOriginMake(x, y, 0)];
    [b copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size
              toBuffer:dst destinationOffset:full * word destinationBytesPerRow:fp * word destinationBytesPerImage:0];
    [b copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(cx, cy, 0)
            sourceSize:MTLSizeMake(cw, ch, 1) toBuffer:dst destinationOffset:crop * word
 destinationBytesPerRow:cp * word destinationBytesPerImage:0];
    [b endEncoding];
    if (std::memcmp([src contents], input.data(), sizeof(input)) ||
        std::memcmp([dst contents], guard.data(), sizeof(guard))) return false;
    [command commit];
    [command waitUntilCompleted];
    if ([command status] != MTLCommandBufferStatusCompleted || [command error]) return false;

    auto expected = guard;
    for (NSUInteger j = 0; j < height; ++j) {
        for (NSUInteger i = 0; i < width; ++i) {
            const bool inside = i >= x && i < x + w && j >= y && j < y + h;
            const auto pixel = input[inside ? patch + (j - y) * pp + (i - x) : base + j * bp + i];
            expected[full + j * fp + i] = pixel;
            if (i >= cx && i < cx + cw && j >= cy && j < cy + ch)
                expected[crop + (j - cy) * cp + (i - cx)] = pixel;
        }
    }
    return !std::memcmp([src contents], input.data(), sizeof(input)) &&
           !std::memcmp([dst contents], expected.data(), sizeof(expected));
}

// Full and partial copies between packed and padded layouts. The expected
// image is built only after the GPU workload has completed.
template <class Device, class Command>
bool textureCopies(Device device, Command cmd, MTLPixelFormat format)
{
    const bool fp = format == MTLPixelFormatRGBA32Float;
    const NSUInteger pixel = fp ? 16 : 4;
    constexpr NSUInteger w = 19, h = 13, offset = 256, stride = 512;
    constexpr NSUInteger bytes = offset * 2 + h * stride;
    auto *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.allowGPUOptimizedContents = NO;
    desc.usage = fp ? MTLTextureUsageShaderRead : MTLTextureUsageUnknown;
    auto src = [device newTextureWithDescriptor:desc];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (!fp) desc.usage |= MTLTextureUsageRenderTarget;
    auto middle = [device newTextureWithDescriptor:desc];
    desc.usage = fp ? MTLTextureUsageShaderWrite : MTLTextureUsageUnknown;
    auto dst = [device newTextureWithDescriptor:desc];
    if (!src || !middle || !dst || !cmd) return false;
    std::array<uint8_t,bytes> data, expected;
    data.fill(0x81);
    expected.fill(0xf1);
    for (NSUInteger y=0; y<h; ++y)
        for (NSUInteger j=0; j<w*pixel; ++j)
            data[offset+stride*y+j] = uint8_t((y*137+j*17) ^ (j>>8));
    auto upload = [device newBufferWithBytes:data.data() length:bytes options:MTLResourceStorageModeShared];
    auto read = [device newBufferWithBytes:expected.data() length:bytes options:MTLResourceStorageModeShared];
    if (!upload || !read) return false;
    auto b = [cmd blitCommandEncoder];
    if (!b) return false;
    const auto origin = MTLOriginMake(0,0,0);
    const auto all = MTLSizeMake(w,h,1);
    [b copyFromBuffer:upload sourceOffset:offset sourceBytesPerRow:stride sourceBytesPerImage:0
           sourceSize:all toTexture:src destinationSlice:0 destinationLevel:0
    destinationOrigin:origin options:MTLBlitOptionNone];
    [b copyFromTexture:src toTexture:middle];
    [b copyFromTexture:middle sourceSlice:0 sourceLevel:0 toTexture:dst destinationSlice:0
      destinationLevel:0 sliceCount:1 levelCount:1];
    [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(2,4,0)
            sourceSize:MTLSizeMake(11,6,1) toTexture:dst destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(8,7,0)];
    [b copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:all
              toBuffer:read destinationOffset:offset destinationBytesPerRow:stride
 destinationBytesPerImage:0 options:MTLBlitOptionNone];
    [b endEncoding];
    if (std::memcmp([read contents],expected.data(),bytes)) return false;
    [cmd commit];
    [cmd waitUntilCompleted];
    if ([cmd status] != MTLCommandBufferStatusCompleted || [cmd error]) return false;
    for (NSUInteger y=0; y<h; ++y)
        for (NSUInteger x=0; x<w; ++x) {
            const bool region = y>=7 && x>=8;
            std::memcpy(expected.data()+offset+stride*y+x*pixel, data.data()+offset+
                        stride*(region ? y-3 : y)+(region ? x-6 : x)*pixel, pixel);
        }
    return !std::memcmp([upload contents],data.data(),bytes) && !std::memcmp([read contents],expected.data(),bytes);
}
} // namespace xmetal::driver::probe
