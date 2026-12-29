// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
// A public Metal client. No driver headers, test transport, device fallback,
// IOSurface installation, direct service open or platform-private selectors.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <array>
#include <cstring>

namespace devicework {
struct Receipt {
    const char *stage = "not-requested";
    NSUInteger sharedBytes = 0;
    NSUInteger pixels = 0;
    NSUInteger covered = 0;
    unsigned completed = 0;
    bool timedOut = false;
    NSInteger error = 0;
};

inline bool declared(id object, Protocol *contract)
{
    if (!object || !contract || ![object conformsToProtocol:contract]) return false;
    for (Class c = object_getClass(object); c; c = class_getSuperclass(c))
        if (class_conformsToProtocol(c, contract)) return true;
    return false;
}

inline bool submit(id<MTLCommandBuffer> cmd, Receipt &result)
{
    auto signal = dispatch_semaphore_create(0);
    [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(signal); }];
    [cmd commit];
    // Do not wait indefinitely for a completion that never arrives. The
    // default retained command keeps all of its storage alive on timeout.
    if (dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) {
        result.timedOut = true;
        return false;
    }
    result.error = cmd.error.code;
    if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) return false;
    ++result.completed;
    return true;
}

inline bool run(id<MTLDevice> device, NSString *path, Receipt &result)
{
    result = {};
    result.stage = "device";
    if (!declared(device, @protocol(MTLDevice)) || !device.registryID) return false;
    result.stage = "fixture";
    if (!path.length) return false;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length < 4 || std::memcmp(data.bytes, "MTLB", 4)) return false;
    auto binary = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    if (!binary) return false;

    result.stage = "queue";
    auto queue = [device newCommandQueue];
    if (!declared(queue, @protocol(MTLCommandQueue)) || queue.device != device) return false;
    auto owned = [&](id<MTLCommandBuffer> cmd) {
        return declared(cmd, @protocol(MTLCommandBuffer)) && cmd.device == device &&
               cmd.commandQueue == queue && cmd.retainedReferences;
    };

    // Verify a cross-page copy, surrounding guard bytes and the source.
    constexpr NSUInteger total = 8192, bytes = 6144, from = 256, to = 512;
    std::array<uint8_t, total> input, expected;
    for (size_t i = 0; i < total; ++i) input[i] = uint8_t(i * 109 + 17 + (i >> 8));
    expected.fill(0xa5);
    result.stage = "buffer";
    auto src = [device newBufferWithBytes:input.data() length:total options:MTLResourceStorageModeShared];
    auto dst = [device newBufferWithBytes:expected.data() length:total options:MTLResourceStorageModeShared];
    auto shared = [&](id<MTLBuffer> buffer) {
        return declared(buffer, @protocol(MTLBuffer)) && buffer.device == device &&
               buffer.storageMode == MTLStorageModeShared && buffer.length == total && buffer.contents;
    };
    if (!shared(src) || !shared(dst) || src == dst || dst.contents == src.contents ||
        std::memcmp(src.contents, input.data(), total) || std::memcmp(dst.contents, expected.data(), total))
        return false;
    result.stage = "blit-encoding";
    auto copy = [queue commandBuffer];
    if (!owned(copy)) return false;
    auto blit = [copy blitCommandEncoder];
    if (!declared(blit, @protocol(MTLBlitCommandEncoder)) || blit.device != device) return false;
    [blit copyFromBuffer:src sourceOffset:from toBuffer:dst destinationOffset:to size:bytes];
    [blit endEncoding];
    result.stage = "blit-completion";
    if (!submit(copy, result)) return false;
    result.stage = "blit-readback";
    std::memcpy(expected.data() + to, input.data() + from, bytes);
    if (std::memcmp(src.contents, input.data(), total) || std::memcmp(dst.contents, expected.data(), total))
        return false;
    result.sharedBytes = bytes;

    result.stage = "library";
    NSError *error = nil;
    auto library = [device newLibraryWithData:binary error:&error];
    if (error || !declared(library, @protocol(MTLLibrary)) || library.device != device) {
        result.error = error.code;
        return false;
    }
    result.stage = "function";
    auto vertex = [library newFunctionWithName:@"passVertex"];
    auto fragment = [library newFunctionWithName:@"passFragment"];
    if (!declared(vertex, @protocol(MTLFunction)) || !declared(fragment, @protocol(MTLFunction)) ||
        vertex.device != device || fragment.device != device ||
        vertex.functionType != MTLFunctionTypeVertex || fragment.functionType != MTLFunctionTypeFragment)
        return false;
    result.stage = "pipeline";
    constexpr NSUInteger w = 64, h = 32;
    constexpr auto format = MTLPixelFormatBGRA8Unorm;
    auto layout = [MTLVertexDescriptor vertexDescriptor];
    for (NSUInteger i = 0; i < 2; ++i) {
        layout.attributes[i].format = MTLVertexFormatFloat4;
        layout.attributes[i].offset = 16 * i;
        layout.attributes[i].bufferIndex = 0;
    }
    layout.layouts[0].stride = 32;
    auto p = [MTLRenderPipelineDescriptor new];
    p.vertexDescriptor = layout;
    p.vertexFunction = vertex;
    p.fragmentFunction = fragment;
    p.colorAttachments[0].pixelFormat = format;
    auto state = [device newRenderPipelineStateWithDescriptor:p error:&error];
    if (error || !declared(state, @protocol(MTLRenderPipelineState)) || state.device != device) {
        result.error = error.code;
        return false;
    }
    result.stage = "target";
    auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModeShared;
    auto texture = [device newTextureWithDescriptor:descriptor];
    if (!declared(texture, @protocol(MTLTexture)) || texture.device != device ||
        texture.width != w || texture.height != h || texture.pixelFormat != format ||
        texture.storageMode != MTLStorageModeShared || !(texture.usage & MTLTextureUsageRenderTarget)) return false;
    std::array<uint8_t, w * h * 4> output{};
    // A diagonal with no sample center on the edge. A clear or an
    // inverted viewport cannot produce the expected two-color image.
    output.fill(0x6b);
    const auto region = MTLRegionMake2D(0, 0, w, h);
    [texture replaceRegion:region mipmapLevel:0 withBytes:output.data() bytesPerRow:4*w];
    const float vertices[][8] = {
        {-1,1,0,1,1,0,0,1}, {-1,-1,0,1,1,0,0,1}, {1,1,0,1,1,0,0,1}
    };
    auto vb = [device newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
    if (!declared(vb, @protocol(MTLBuffer)) || vb.device != device ||
        vb.length != sizeof(vertices) || !vb.contents || std::memcmp(vb.contents, vertices, sizeof(vertices)))
        return false;
    result.stage = "render-encoding";
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto draw = [queue commandBuffer];
    if (!owned(draw)) return false;
    auto encoder = [draw renderCommandEncoderWithDescriptor:pass];
    if (!declared(encoder, @protocol(MTLRenderCommandEncoder)) || encoder.device != device) return false;
    [encoder setRenderPipelineState:state];
    [encoder setVertexBuffer:vb offset:0 atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    result.stage = "render-completion";
    if (!submit(draw, result)) return false;
    result.stage = "render-readback";
    output.fill(0);
    [texture getBytes:output.data() bytesPerRow:4*w fromRegion:region mipmapLevel:0];
    for (size_t i = 0; i < output.size(); i += 4) {
        const auto x = (i / 4) % w, y = (i / 4) / w;
        if ((2*x + 1)*h + (2*y + 1)*w < 2*w*h) {
            if (output[i] || output[i+1] || output[i+2] != 255 || output[i+3] != 255) return false;
            ++result.covered;
        } else if (output[i] != 0x6b || output[i+1] != 0x6b ||
                   output[i+2] != 0x6b || output[i+3] != 0x6b) return false;
        ++result.pixels;
    }
    result.stage = "verified";
    return result.completed == 2 && result.pixels == w*h && result.covered == w*h/2 && result.sharedBytes == bytes;
}
} // namespace devicework
