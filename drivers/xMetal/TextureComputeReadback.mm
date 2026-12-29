// SPDX-License-Identifier: BSD-2-Clause-Patent
// The Mac reference links only Apple's public frameworks. The device target
// uses xMetal's own MTLB reader, compiler, descriptors and direct A840 queue.
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Queue = id<MTLCommandQueue>;
using Command = id<MTLCommandBuffer>;
using Texture = id<MTLTexture>;
#else
#import "xMetalLibrary.h"
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Queue = xMetalCommandQueue *;
using Command = xMetalCommandBuffer *;
using Texture = xMetalTexture *;
#endif
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

namespace {
constexpr size_t pad = 256;
constexpr uint8_t guard = 0x9d;
using Pixel = std::array<uint8_t, 4>;
enum class Op { Copy, Rotate, Blend };

struct Plan {
    NSString *__unsafe_unretained name;
    Op op;
    uint32_t first, output;
};

Library load(Device device, const char *path)
{
    auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!data.length) return nil;
    auto bytes = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    auto lib = [device newLibraryWithData:bytes error:&error];
    if (!lib) std::fprintf(stderr, "Metal library failed %ld\n", (long)error.code);
    return lib;
}

bool finish(Command cmd, uint64_t &completed)
{
    if (!cmd) return false;
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr, "Command failed %ld\n", (long)cmd.error.code);
        return false;
    }
#ifdef XMETAL_APPLE_REFERENCE
    if (!(cmd.GPUEndTime > cmd.GPUStartTime && cmd.GPUStartTime > 0)) return false;
    ++completed;
#else
    if (!cmd.submittedFence || cmd.submittedFence <= completed) return false;
    completed = cmd.submittedFence;
#endif
    return true;
}

// Explicitly different red, green and blue values for every row. The blend
// input is premultiplied, with exact 0/1 alpha so no UNORM tolerance is needed.
Pixel sample(uint32_t x, uint32_t y, unsigned slot)
{
    if (slot == 1 && ((x + 3*y) % 5) < 2) return {0,0,0,0};
    const auto seed = x * 61 + y * 149 + slot * 79;
    return {uint8_t(seed), uint8_t(seed * 7 + 31), uint8_t(seed * 13 + 42), 255};
}

void encode(uint8_t *dst, Pixel color, MTLPixelFormat format)
{
    if (format == MTLPixelFormatBGRA8Unorm) std::swap(color[0],color[2]);
    if (format == MTLPixelFormatRGBA32Float) {
        std::array<float,4> rgba{};
        for (size_t i = 0; i < 4; ++i) rgba[i] = float(color[i]) / 256.f;
        rgba[3] = color[3] ? 1.f : 0.f;
        std::memcpy(dst, rgba.data(), sizeof(rgba));
    } else std::memcpy(dst, color.data(), 4);
}

bool equal(const uint8_t *actual, const std::vector<uint8_t> &expected,
           size_t pitch, size_t texel, bool report)
{
    if (!actual) return false;
    for (size_t i = 0; i < expected.size(); ++i) {
        if (actual[i] == expected[i]) continue;
        if (report) {
            if (i < pad || i >= expected.size() - pad)
                std::fprintf(stderr,"outer guard byte=%zu\n",i);
            else {
                const auto row = (i-pad) / pitch, off = (i-pad) % pitch;
                std::fprintf(stderr,"row=%zu x=%zu storage-channel=%zu byte=%zu got=%u expected=%u\n",
                    row, off/texel, (off%texel)/(texel/4), off%texel, actual[i], expected[i]);
            }
        }
        return false;
    }
    return true;
}

bool exercise(Queue queue, Library lib, const Plan &plan, MTLPixelFormat format, unsigned w, unsigned h,
              uint64_t &completed)
{
    auto device = queue.device;
    const bool blend = plan.op == Op::Blend;
    const unsigned count = blend ? 3 : 2;
    const unsigned width = w+5, height = h+2;
    const size_t texel = format == MTLPixelFormatRGBA32Float ? 16 : 4;
    const size_t pitch = ((width + 9) * texel + 255) & ~size_t(255);
    const size_t layer = pitch * height + 2 * pad, total = count * layer;
    std::vector<uint8_t> upload(total, guard);
    const auto offset = [&](unsigned slot, unsigned x, unsigned y) {
        return slot * layer + pad + y * pitch + x * texel;
    };
    for (unsigned i = 0; i < count; ++i)
        for (unsigned y = 0; y < height; ++y)
            for (unsigned x = 0; x < width; ++x)
                encode(upload.data()+offset(i,x,y), sample(x,y,i+1==count?2:i), format);
    auto expected = upload;
    for (unsigned y = 0; y < h; ++y) for (unsigned x = 0; x < w; ++x) {
        auto pixel = sample(x,y,0);
        if (plan.op == Op::Rotate) pixel = {pixel[2],pixel[0],pixel[1],pixel[3]};
        if (blend && sample(x,y,1)[3]) pixel = sample(x,y,1);
        encode(expected.data()+offset(count-1,x,y),pixel,format);
    }
    auto src = [device newBufferWithBytes:upload.data() length:total options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithLength:total options:MTLResourceStorageModeShared];
    if (!src || !dst || !src.contents || !dst.contents) return false;
    std::memset(dst.contents,guard,total);
    Texture images[3]{};
    for (unsigned i = 0; i < count; ++i) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = i + 1 == count ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        images[i] = [device newTextureWithDescriptor:d];
        if (!images[i]) return false;
    }
    auto fn = [lib newFunctionWithName:plan.name];
    if (!fn) return false;
    NSError *error = nil;
    auto pipeline = [device newComputePipelineStateWithFunction:fn error:&error];
    if (!pipeline || pipeline.maxTotalThreadsPerThreadgroup < 64 || pipeline.staticThreadgroupMemoryLength)
        return false;
    const auto size = MTLSizeMake(width,height,1);
    const auto origin = MTLOriginMake(0,0,0);
    auto write = [queue commandBuffer];
    auto a = [write blitCommandEncoder];
    if (!a) return false;
    for (unsigned i = 0; i < count; ++i)
        [a copyFromBuffer:src sourceOffset:offset(i,0,0) sourceBytesPerRow:pitch sourceBytesPerImage:0
             sourceSize:size toTexture:images[i] destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [a endEncoding];
    if (!finish(write,completed)) return false;
    auto compute = [queue commandBuffer];
    auto enc = [compute computeCommandEncoder];
    if (!enc) return false;
    [enc setComputePipelineState:pipeline];
    [enc setTexture:images[0] atIndex:plan.first];
    if (blend) [enc setTexture:images[1] atIndex:1];
    [enc setTexture:images[count-1] atIndex:plan.output];
    const auto threads = MTLSizeMake(8,8,1);
    if (w % 16) [enc dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:threads];
    else [enc dispatchThreadgroups:MTLSizeMake(w/8,h/8,1) threadsPerThreadgroup:threads];
    [enc endEncoding];
    if (!finish(compute,completed)) return false;
    auto read = [queue commandBuffer];
    auto b = [read blitCommandEncoder];
    if (!b) return false;
    for (unsigned i = 0; i < count; ++i)
        [b copyFromTexture:images[i] sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                  toBuffer:dst destinationOffset:offset(i,0,0) destinationBytesPerRow:pitch destinationBytesPerImage:0];
    [b endEncoding];
    if (!finish(read,completed)) return false;
    const auto *out = static_cast<const uint8_t *>(dst.contents);
    if (std::memcmp(src.contents,upload.data(),total) || !equal(out,expected,pitch,texel,true)) return false;
#ifdef XMETAL_APPLE_REFERENCE
    // Corrupt only detached copies after recording the actual GPU result.
    std::vector<uint8_t> detached(out,out+total);
    for (const auto point : {size_t(0), offset(0,1,1), offset(count-1,0,0),
            offset(count-1,w-1,h-1), offset(count-1,w,h-1), offset(count-1,0,h),
            offset(count-1,width,0), total-1}) {
        detached[point] ^= 1;
        if (equal(detached.data(),expected,pitch,texel,false)) return false;
        detached[point] ^= 1;
    }
#endif
    return true;
}
} // namespace

int main(int argc, char **argv)
{
    if (argc != 4 || std::strcmp(argv[1],"--verify-textures")) return 2;
    @autoreleasepool {
#ifdef XMETAL_APPLE_REFERENCE
        Device device = MTLCreateSystemDefaultDevice();
        if (!device) return 1;
        std::printf("Apple reference on %s\n",device.name.UTF8String);
#else
        NSError *openError = nil;
        Device device = [xMetalDevice openWithError:&openError];
        if (!device || device.chipID != 0x44050a31) return 1;
        std::printf("xMetal chip=%#x\n",device.chipID);
#endif
        auto queue = [device newCommandQueue];
        auto matrix = load(device,argv[2]), probe = load(device,argv[3]);
        if (!queue || !matrix || !probe) return 1;
        const Plan plans[] = {{@"copyPixels", Op::Copy, 0, 1}, {@"blendPixels", Op::Blend, 0, 2},
                              {@"probeChannels", Op::Rotate, 3, 7}};
        uint64_t completed = 0, pixels = 0;
        for (const auto &plan : plans)
            for (auto format : {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA32Float})
                for (auto size : {MTLSizeMake(8,8,1), MTLSizeMake(72,24,1), MTLSizeMake(256,40,1)})
                    @autoreleasepool {
                        bool ok = exercise(queue,plan.op == Op::Rotate ? probe : matrix, plan, format,
                                           unsigned(size.width),unsigned(size.height),completed);
                        std::printf("%s fn=%s fmt=%lu grid=%lux%lu completed=%llu\n",
                                    ok?"PASS":"FAIL",plan.name.UTF8String,(unsigned long)format,
                                    (unsigned long)size.width,(unsigned long)size.height,completed);
                        if (!ok) return 1;
                        pixels += size.width * size.height;
                    }
        std::printf("PASS 27 texture dispatches, %llu output pixels, source and edge guards\n",pixels);
        return 0;
    }
}
