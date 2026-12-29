// SPDX-License-Identifier: BSD-2-Clause-Patent
// Offline Apple reference or direct xMetal readback. The two targets have
// opposite byte order. Only a completed GPU draw may provide their contents.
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
#include <array>
#include <cstdio>
#include <cstring>
#include <time.h>
#include <vector>
#ifdef XMETAL_SYSTEM_PROBE
#include "tests/SystemProbe.hpp"
#endif
#ifdef XMETAL_WAVE1_APP
#include "tests/wave1/Wave1.hpp"
#ifdef XMETAL_WAVE2
#include "NativePrograms.hpp"
#endif
#else
using Wave1Trace = void (*)(Device, const char *, const char *, const char *, uint64_t);
#endif

namespace {
struct Vertex {
    float position[4], uv[2], tint[4];
};
static_assert(sizeof(Vertex) == 40);
using Pixel = std::array<uint8_t, 4>;
enum class Path { Default, Sysmem, Gmem, Compressed };
enum class Scene { Gradient, Layers, Partial };
struct Sample {
    Wave1Trace trace;
    const char *mode, *scene;
    uint64_t commitNs = 0, waitNs = 0, fence = 0;
#ifdef XMETAL_SYSTEM_PROBE
    systemprobe::Gradient *result = nullptr;
#endif
    void mark(Device device, const char *phase, uint64_t serial = 0) const
    {
        if (trace) trace(device, mode, scene, phase, serial);
    }
};

constexpr MTLScissorRect damage{448, 1200, 320, 384};
static MTLScissorRect layer(unsigned i, unsigned width, unsigned height)
{
    const unsigned x = 64 * i, y = 128 * i;
    return {x, y, width - 2*x, height - 2*y};
}
static bool contains(MTLScissorRect r, unsigned x, unsigned y)
{
    return x >= r.x && x - r.x < r.width && y >= r.y && y - r.y < r.height;
}

// Both directions use a Metal texture blit, outside the draw being tested.
// A private target must never expose a CPU view of compressed contents.
template<class Texture>
uint64_t movePair(Queue queue, Texture a, Texture b, Texture x, Texture y)
{
    auto cmd = [queue commandBuffer];
    auto enc = [cmd blitCommandEncoder];
    if (!cmd || !enc) return 0;
    [enc copyFromTexture:a toTexture:x];
    [enc copyFromTexture:b toTexture:y];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) return 0;
#ifndef XMETAL_APPLE_REFERENCE
    return cmd.submittedFence;
#else
    return 1;
#endif
}

bool paint(Device d, Library lib, Queue queue, NSString *vertex, NSString *fragment, unsigned width,
           unsigned height, bool half, bool direct, bool inlineData, bool moved,
           Path path = Path::Default, Scene scene = Scene::Gradient, Sample *sample = nullptr)
{
    if (path != Path::Default && (width != 1272 || height != 2772) &&
        !(path == Path::Gmem && width == 2048 && height == 2304)) return false;
    const bool gpuOnly = path == Path::Compressed;
    auto v = [lib newFunctionWithName:vertex], f = [lib newFunctionWithName:fragment];
    if (!v || !f) return false;
    NSError *error = nil;
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pd.colorAttachments[1].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    layout.attributes[0].format = MTLVertexFormatFloat4;
    layout.attributes[1].format = MTLVertexFormatFloat2;
    layout.attributes[1].offset = offsetof(Vertex, uv);
    layout.attributes[3].format = MTLVertexFormatFloat4;
    layout.attributes[3].offset = offsetof(Vertex, tint);
    layout.layouts[0].stride = sizeof(Vertex);
    pd.vertexDescriptor = layout;
#ifdef XMETAL_APPLE_REFERENCE
    pd.vertexFunction = v;
    pd.fragmentFunction = f;
    auto state = [d newRenderPipelineStateWithDescriptor:pd error:&error];
#else
    auto state = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr, "Pipeline %s + %s failed, code %ld\n", vertex.UTF8String, fragment.UTF8String,
                     long(error.code));
        return false;
    }
    const auto region = MTLRegionMake2D(0, 0, width, height);
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                width:width height:height mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto source = [d newTextureWithDescriptor:td];
    td.usage = MTLTextureUsageRenderTarget;
    auto first = [d newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto second = [d newTextureWithDescriptor:td];
    auto stageFirst = first, stageSecond = second;
    if (gpuOnly) {
        td.storageMode = MTLStorageModePrivate;
        td.allowGPUOptimizedContents = YES;
        second = [d newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        first = [d newTextureWithDescriptor:td];
        if (!stageFirst || !stageSecond || !first || !second ||
            first.storageMode != MTLStorageModePrivate || second.storageMode != MTLStorageModePrivate) return false;
    }
    auto filter = [MTLSamplerDescriptor new];
    filter.minFilter = filter.magFilter = MTLSamplerMinMagFilterNearest;
    auto sampler = [d newSamplerStateWithDescriptor:filter];
    if (!source || !first || !second || first == second || first == source || second == source || !sampler)
        return false;

    constexpr size_t guard = 256;
    const size_t stride = ((4 * width + 63u) & ~63u) + 64;
    const size_t bytes = stride * height + 2 * guard;
    std::vector<uint8_t> input(bytes, 0xd5), actual(bytes, 0x69);
    if (sample) sample->mark(d, "allocated");
    for (unsigned y = 0; y < height; ++y)
        for (unsigned x = 0; x < width; ++x)
            for (unsigned c = 0; c < 4; ++c)
                input[guard + y * stride + x * 4 + c] = uint8_t((x * 89 + y * 37 + c * 127) ^ (x >> 6));
    [source replaceRegion:region mipmapLevel:0 withBytes:input.data()+guard bytesPerRow:stride];
    [stageFirst replaceRegion:region mipmapLevel:0 withBytes:actual.data()+guard bytesPerRow:stride];
    [stageSecond replaceRegion:region mipmapLevel:0 withBytes:actual.data()+guard bytesPerRow:stride];
    if (gpuOnly) {
        if (sample) sample->mark(d, "upload");
        auto fence = movePair(queue,stageFirst,stageSecond,first,second);
        if (!fence) return false;
        if (sample) sample->mark(d, "uploaded", fence);
    }

    const float scale = direct ? 1 : 2;
    Vertex quad[] = {
        {{-0.5f,  0.5f,0,1}, {0,0}, {1,1,1,1}},
        {{-0.5f, -0.5f,0,1}, {0,scale}, {1,1,1,1}},
        {{ 0.5f,  0.5f,0,1}, {scale,0}, {1,1,1,1}},
        {{ 0.5f, -0.5f,0,1}, {scale,scale}, {1,1,1,1}},
    };
    auto vb = inlineData ? nil : [d newBufferWithBytes:quad length:sizeof(quad) options:MTLResourceStorageModeShared];
    if (!inlineData && !vb) return false;
    alignas(16) float matrix[] = {2,0,0,0, 0,2,0,0, 0,0,1,0, 0,0,0,1};
    alignas(16) float rect[] = {0.5f,0.5f,0,0};
    alignas(16) uint32_t bounds[] = {0x3e800000,0x3f400000,0x3c000000,0x3c003c00,0,0x3f800000,0x3f800000,0x3f800000};
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (unsigned i = 0; i < 2; ++i) {
        pass.colorAttachments[i].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    auto cmd = [queue commandBuffer];
#ifdef XMETAL_APPLE_REFERENCE
    pass.colorAttachments[0].texture = first;
    pass.colorAttachments[1].texture = second;
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
#else
    xMetalRenderCommandEncoder *enc;
    if (path == Path::Default) {
        enc = [cmd renderCommandEncoderWithDescriptor:pass colorTexture:first secondaryTexture:second];
    } else {
        auto local = [xMetalRenderPassDescriptor new];
        local.colorTexture = first;
        local.secondaryColorTexture = second;
        local.loadAction = local.secondaryLoadAction = MTLLoadActionLoad;
        local.storeAction = local.secondaryStoreAction = MTLStoreActionStore;
        local.executionMode = path == Path::Sysmem ? xMetalRenderModeSysmem :
                              gpuOnly ? xMetalRenderModeGmemCompressed : xMetalRenderModeGmem;
        if (scene == Scene::Partial && path != Path::Sysmem)
            local.renderArea = MTLRegionMake2D(damage.x, damage.y, damage.width, damage.height);
        enc = [cmd renderCommandEncoderWithDescriptor:local];
    }
#endif
    if (!cmd || !enc) return false;
    [enc setRenderPipelineState:state];
    if (inlineData) [enc setVertexBytes:quad length:sizeof(quad) atIndex:0];
    else [enc setVertexBuffer:vb offset:0 atIndex:0];
    [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
    if (!direct) [enc setVertexBytes:rect length:sizeof(rect) atIndex:3];
    [enc setFragmentTexture:source atIndex:moved ? 31 : 3];
    [enc setFragmentSamplerState:sampler atIndex:moved ? 15 : 0];
    [enc setFragmentBytes:bounds length:half ? 16 : 32 atIndex:moved ? 30 : 1];
    std::memset(bounds, 0, sizeof(bounds));
    std::memset(matrix, 0, sizeof(matrix));
    const unsigned layers = scene == Scene::Layers ? 4u : 1u;
    for (unsigned j = 0; j < layers; ++j) {
        if (scene == Scene::Partial) [enc setScissorRect:damage];
        if (scene == Scene::Layers) [enc setScissorRect:layer(j,width,height)];
        if (j) {
            for (auto &v : quad) for (unsigned k = 0; k < 3; ++k)
                v.tint[k] = k == j-1 ? 0.0f : 1.0f;
            [enc setVertexBytes:quad length:sizeof(quad) atIndex:0];
        }
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    [enc endEncoding];
    if (sample) sample->mark(d, "draw");
#ifdef XMETAL_SYSTEM_PROBE
    sample->result->stage = "submit";
    auto done = dispatch_semaphore_create(0);
    [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(done); }];
#endif
    const auto start = sample ? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) : 0;
    [cmd commit];
    const auto submitted = sample ? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) : 0;
#ifdef XMETAL_SYSTEM_PROBE
    sample->result->stage = "completion";
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) {
        sample->result->timeout = true;
        return false;
    }
    sample->result->error = cmd.error.code;
#else
    [cmd waitUntilCompleted];
#endif
    if (sample) {
        sample->commitNs = submitted - start;
        sample->waitNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - submitted;
#ifndef XMETAL_APPLE_REFERENCE
        sample->fence = cmd.submittedFence;
#endif
    }
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr, "Draw status %lu, error %s\n", (unsigned long)cmd.status,
                     cmd.error.description.UTF8String ?: "none");
        return false;
    }
#ifndef XMETAL_APPLE_REFERENCE
    if (!cmd.submittedFence) return false;
#endif
    if (sample) sample->mark(d, "completed", sample->fence);
#ifdef XMETAL_SYSTEM_PROBE
    sample->result->stage = "readback";
#endif
    if (gpuOnly) {
        if (sample) sample->mark(d, "readback");
        auto fence = movePair(queue,first,second,stageFirst,stageSecond);
        if (!fence) return false;
        if (sample) sample->mark(d, "read", fence);
    }
    for (unsigned i = 0; i < 3; ++i) {
        auto t = i == 2 ? source : i == 1 ? stageSecond : stageFirst;
        std::fill(actual.begin(), actual.end(), 0x69);
        [t getBytes:actual.data()+guard bytesPerRow:stride fromRegion:region mipmapLevel:0];
        for (size_t pos = 0; pos < bytes; ++pos) {
            uint8_t expected = 0x69;
            if (pos >= guard && pos < bytes - guard && (pos - guard)%stride < 4*width) {
                const unsigned x = unsigned((pos - guard)%stride)/4;
                const bool outside = 4*x + 2 < width || 4*x + 2 > 3*width;
                const unsigned c = pos%4, channel = i == 1 && !(c & 1) ? 2-c : c;
                constexpr Pixel edge = {0,255,255,255};
                expected = i != 2 && outside ? edge[channel] : input[pos - c + channel];
                if (i != 2 && scene != Scene::Gradient) {
                    const unsigned y = unsigned((pos-guard)/stride);
                    if (scene == Scene::Partial && !contains(damage,x,y)) expected = 0x69;
                    if (scene == Scene::Layers) {
                        unsigned top = 0;
                        while (top+1 < layers && contains(layer(top+1,width,height),x,y)) ++top;
                        if (top && channel == top-1) expected = 0;
                    }
                }
            }
            if (actual[pos] != expected) {
                std::fprintf(stderr, "%s + %s %ux%u texture %u byte %zu expected %u found %u\n",
                        vertex.UTF8String, fragment.UTF8String, width, height, i, pos, expected, actual[pos]);
                return false;
            }
        }
    }
    return true;
}
}

#ifdef XMETAL_WAVE2
bool runBinning(xMetalDevice *d, xMetalLibrary *lib, FILE *csv)
{
    constexpr unsigned width = 2048, height = 2304;
    Sample sample{nullptr, nullptr, nullptr};
    const bool pixels = paint(d,lib,[d newCommandQueue],@"panel32",@"border32",width,height,
                              false,false,true,false,Path::Gmem,Scene::Layers,&sample);
    const auto bin = d.session->binnedFence();
    const bool ok = pixels && sample.fence && bin == sample.fence;
    std::fprintf(csv,"vsc,1,%u,%u,%u,%llu,%llu,%llu,%llu,%s\n",width,height,
                 pixels ? width*height*2 : 0,sample.commitNs,sample.waitNs,sample.fence,bin,ok?"PASS":"FAIL");
    return ok;
}
#endif

#ifdef XMETAL_SYSTEM_PROBE
bool systemprobe::draw(id<MTLDevice> device, NSString *path, Gradient &result)
{
    result = {};
    result.stage = "library";
    NSError *error = nil;
    auto library = [device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    if (!library || error || library.device != device) {
        result.error = error.code;
        return false;
    }
    result.stage = "queue";
    auto queue = [device newCommandQueue];
    if (!queue || queue.device != device) return false;
    result.stage = "encode";
    Sample sample{nullptr, nullptr, nullptr};
    sample.result = &result;
    bool ok = paint(device, library, queue, @"panelDirect", @"border32", Gradient::width, Gradient::height,
                    false, true, true, false, Path::Default, Scene::Gradient, &sample);
    result.commitNs = sample.commitNs;
    result.waitNs = sample.waitNs;
    if (ok) result.stage = "verified";
    return ok;
}
#else
#ifdef XMETAL_WAVE1_APP
int runWave1(int argc, const char *const *argv, FILE *csv, Wave1Trace trace)
#else
int main(int argc, char **argv)
#endif
{
#ifndef XMETAL_WAVE1_APP
    constexpr auto csv = static_cast<FILE *>(nullptr);
    constexpr Wave1Trace trace = nullptr;
#endif
    if (argc != 3) return 2;
    const bool stock = !std::strcmp(argv[1], "--verify-system-gradients");
    const bool panelStock = !std::strcmp(argv[1], "--verify-system-modes");
    const bool panel = panelStock || !std::strcmp(argv[1], "--verify-modes");
    if (!stock && !panel && std::strcmp(argv[1], "--verify-gradients")) return 2;
    @autoreleasepool {
        NSError *error = nil;
#ifdef XMETAL_APPLE_REFERENCE
        Device d = MTLCreateSystemDefaultDevice();
        if (!d) return 3;
        std::printf("Apple reference on %s\n", d.name.UTF8String);
#else
        Device d = [xMetalDevice openWithError:&error];
        if (!d || error || d.chipID != 0x44050a31 || !d.registryID) {
            std::fprintf(stderr, "Device chip %#x, error %s\n", d.chipID, error.description.UTF8String ?: "none");
            return 3;
        }
        std::printf("xMetal registryID=0x%llx\n", (unsigned long long)d.registryID);
#endif
        auto url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
        auto lib = [d newLibraryWithURL:url error:&error];
        auto q = [d newCommandQueue];
        if (!lib || error || !q) {
            std::fprintf(stderr, "Library %s, queue %d, error %s\n", argv[2], q != nil,
                         error.description.UTF8String ?: "none");
            return 4;
        }
        if (panel) {
            if (csv) std::fputs("mode,scene,result,commit_ns,wait_ns,total_ns,fence\n", csv);
            int result = 0;
            for (Path path : {Path::Sysmem, Path::Gmem, Path::Compressed}) {
#ifdef XMETAL_APPLE_REFERENCE
                // Apple decides its own tile mode. Compare observable semantics
                // for shared and private storage only, with no Adreno metrics.
                if (path == Path::Gmem) continue;
                const char *name = path == Path::Sysmem ? "Apple shared" : "Apple private";
#else
                const char *name = path == Path::Sysmem ? "sysmem" : path == Path::Gmem ? "gmem" : "gmem-ubwc6";
#endif
                for (Scene scene : {Scene::Gradient, Scene::Layers, Scene::Partial}) {
                    const char *work = scene == Scene::Gradient ? "gradient" :
                                       scene == Scene::Layers ? "composite" : "partial-redraw";
                    Sample sample{trace, name, work};
                    sample.mark(d, "begin");
                    const auto start = csv ? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) : 0;
                    bool ok;
                    @autoreleasepool {
                        ok = paint(d, lib, q, panelStock ? @"std_vert1_lpf" : @"panel32",
                                   panelStock ? @"axial_shading_frag_lpf" : @"border32",
                                   1272, 2772, false, false, true, false, path, scene, csv ? &sample : nullptr);
                        sample.mark(d, ok ? "checked" : "failed", sample.fence);
                    }
                    sample.mark(d, "released", sample.fence);
                    if (csv) {
                        std::fprintf(csv, "%s,%s,%s,%llu,%llu,%llu,%llu\n", name, work, ok ? "PASS" : "FAIL",
                                     sample.commitNs, sample.waitNs, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start,
                                     sample.fence);
                        std::fflush(csv);
                    }
                    if (!ok) {
                        std::fprintf(stderr, "FAILED %s %s\n", name, work);
                        if (!csv || !sample.fence) return 6;
                        result = 6;
                        continue;
                    }
                    std::printf("PASS %s %s %u draws, 7051968 output pixels + source + guards\n",
                                name, work, scene == Scene::Layers ? 4 : 1);
                }
            }
            return result;
        }
        unsigned frames = 0;
        uint64_t pixels = 0;
        for (unsigned w : {1u, 67u, 1272u}) {
            const unsigned h = w == 1272 ? 2772 : w == 1 ? 1 : 31;
            for (unsigned i = 0; i < 4; ++i) @autoreleasepool {
                const bool half = i & 1, direct = (i & 2) && (stock || !half);
                const bool moved = !stock && i == 3;
                NSString *suffix = half ? @"lph" : @"lpf";
                NSString *vs = stock ? [(direct ? @"std_vert2_" : @"std_vert1_") stringByAppendingString:suffix]
                                     : direct ? @"panelDirect" : half ? @"panel16" : @"panel32";
                NSString *fs = stock ? [@"axial_shading_frag_" stringByAppendingString:suffix]
                                     : moved ? @"movedSlots" : half ? @"border16" : @"border32";
                if (!paint(d, lib, q, vs, fs, w, h, half, direct, i == 1 || i == 2, moved)) return 5;
                ++frames;
                pixels += uint64_t(w)*h*2;
            }
        }
        std::printf("PASS %u dual-target draws, %llu pixels, RGBA and BGRA, unchanged inputs and guards\n",
                    frames, (unsigned long long)pixels);
    }
    return 0;
}
#endif
