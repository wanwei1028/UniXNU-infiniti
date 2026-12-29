// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <algorithm>
#include <array>
#include <cstring>
#include <cstdio>
#include <vector>

namespace private_mask {
struct Petal { MTLPixelFormat format; unsigned side, levels; };
constexpr Petal celosia[] = {
    {MTLPixelFormatR8Unorm,1024,11}, {MTLPixelFormatR8Unorm,768,10}, {MTLPixelFormatR8Unorm,768,10},
    {MTLPixelFormatBGRA8Unorm,512,10}, {MTLPixelFormatBGRA8Unorm,512,10}, {MTLPixelFormatR8Unorm,512,10},
    {MTLPixelFormatR8Unorm,1024,11}, {MTLPixelFormatR8Unorm,1024,11}, {MTLPixelFormatR8Unorm,1024,11},
    {MTLPixelFormatBGRA8Unorm,768,10}, {MTLPixelFormatBGRA8Unorm,768,10}, {MTLPixelFormatR8Unorm,128,8}
};
constexpr unsigned levels = celosia[0].levels;

inline MTLTextureDescriptor *descriptor(MTLStorageMode storage, Petal p=celosia[0])
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:p.format
        width:p.side height:p.side mipmapped:YES];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = storage;
    return d;
}

template<class Command, class Texture>
bool transfer(Command command, Texture upload, Texture image, Texture readback, bool generate)
{
    auto blit = [command blitCommandEncoder];
    if (!blit) return false;
    if (generate) {
        [blit copyFromTexture:upload sourceSlice:0 sourceLevel:0 toTexture:image destinationSlice:0
             destinationLevel:0 sliceCount:1 levelCount:1];
        [blit generateMipmapsForTexture:image];
    } else [blit copyFromTexture:upload toTexture:image];
    [blit copyFromTexture:image toTexture:readback];
    [blit endEncoding];
    [command commit];
    [command waitUntilCompleted];
    return [command status] == MTLCommandBufferStatusCompleted && ![command error];
}

template<class Command, class Texture, class Buffer>
bool patch(Command cmd, Texture image, Buffer upload, Buffer readback)
{
    auto blit=[cmd blitCommandEncoder];
    if (!upload || !readback || !blit) return false;
    const auto size=MTLSizeMake(23,8,1);
    const auto origin=MTLOriginMake(4,6,0);
    [blit copyFromBuffer:upload sourceOffset:13 sourceBytesPerRow:41 sourceBytesPerImage:328
           sourceSize:size toTexture:image destinationSlice:0 destinationLevel:5 destinationOrigin:origin];
    [blit copyFromTexture:image sourceSlice:0 sourceLevel:5 sourceOrigin:origin sourceSize:size toBuffer:readback
           destinationOffset:18 destinationBytesPerRow:47 destinationBytesPerImage:376];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    return [cmd status] == MTLCommandBufferStatusCompleted && ![cmd error];
}

template<class Device, class Queue, class Texture>
bool verifyPixels(Device device, Queue queue, Texture image, unsigned slot)
{
    const auto p=celosia[slot];
    auto upload = [device newTextureWithDescriptor:descriptor(MTLStorageModeShared,p)];
    auto readback = [device newTextureWithDescriptor:descriptor(MTLStorageModeShared,p)];
    if (!upload || !readback || !image || [image mipmapLevelCount] != p.levels ||
        [image pixelFormat] != p.format || [image width] != p.side || [image height] != p.side) return false;
    const unsigned cpp=p.format==MTLPixelFormatR8Unorm ? 1 : 4;
    std::vector<uint8_t> data(p.side*p.side*cpp), result(data.size());
    for (bool generate : {false,true}) {
        auto fill = [&](unsigned level) {
            const unsigned side = p.side >> level;
            for (unsigned i=0; i<side*side*cpp; ++i)
                data[i] = uint8_t(13*slot + (generate ? 0x65+17*(i%cpp) : 53*level + 19*i + 37*(i/(side*cpp))));
            return side;
        };
        for (unsigned i=0; i<(generate ? 1 : p.levels); ++i) {
            const auto n = fill(i);
            [upload replaceRegion:MTLRegionMake2D(0,0,n,n) mipmapLevel:i withBytes:data.data() bytesPerRow:n*cpp];
        }
        if (!transfer([queue commandBuffer],upload,image,readback,generate)) return false;
        for (unsigned i=0; i<p.levels; ++i) {
            const auto n = fill(i);
            [readback getBytes:result.data() bytesPerRow:n*cpp fromRegion:MTLRegionMake2D(0,0,n,n) mipmapLevel:i];
            const auto mismatch = std::mismatch(data.begin(),data.begin()+n*n*cpp,result.begin());
            if (mismatch.first != data.begin()+n*n*cpp) {
                std::fprintf(stderr,"Mercury slot=%u generate=%d level=%u index=%td expected=%u got=%u\n",slot,generate,i,
                    mismatch.first-data.begin(),*mismatch.first,*mismatch.second);
                return false;
            }
        }
    }
    std::printf("PASS Mercury slot=%u %ux%u %s upload, generation and readback, %u levels\n",
                slot,p.side,p.side,cpp==1?"R8":"BGRA8",2*p.levels);
    if (slot) return true;
    std::array<uint8_t,512> guarded{};
    guarded.fill(0xd7);
    for (unsigned i=0; i<guarded.size(); ++i) data[i]=uint8_t(59*i+17);
    auto input=[device newBufferWithBytes:data.data() length:guarded.size() options:MTLResourceStorageModeShared];
    auto output=[device newBufferWithBytes:guarded.data() length:guarded.size() options:MTLResourceStorageModeShared];
    if (!patch([queue commandBuffer],image,input,output)) return false;
    for (unsigned i=0; i<8; ++i) std::memcpy(guarded.data()+18+i*47,data.data()+13+i*41,23);
    if (std::memcmp([output contents],guarded.data(),guarded.size()) ||
        std::memcmp([input contents],data.data(),guarded.size())) return false;
    std::puts("PASS Mercury private R8 1024x1024 guarded L5 patch");
    return true;
}
} // namespace private_mask
