// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "SystemProbe.hpp"
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/CAMetalLayer.h>
#include <cmath>
#include <cstring>
#include <initializer_list>
#include <vector>
#import <CoreGraphics/CoreGraphics.h>

namespace systemprobe {
bool finish(id<MTLCommandBuffer> command, NSMutableDictionary *report)
{
    if (!command) return false;
    auto done = dispatch_semaphore_create(0);
    [command addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(done); }];
    [command commit];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC))) {
        report[@"timeout"] = @YES;
        return false;
    }
    report[@"commandStatus"] = @(command.status);
    report[@"commandError"] = @(command.error.code);
    return command.status == MTLCommandBufferStatusCompleted && !command.error;
}

static id<MTLCommandBuffer> clear(id<MTLCommandQueue> queue, id<MTLTexture> image)
{
    if (!queue || !image || queue.device != image.device || image.pixelFormat != MTLPixelFormatBGRA8Unorm)
        return nil;
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = image;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1);
    auto command = [queue commandBuffer];
    auto encoder = [command renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return nil;
    [encoder endEncoding];
    return command;
}

NSDictionary *surface(id<MTLDevice> device)
{
    constexpr size_t w = 1272, h = 128, row = 4*w, pitch = 5120, padding = 256;
    constexpr size_t bytes = pitch*h, packed = row*h;
    NSMutableDictionary *result = [@{@"stage": @"create", @"verified": @NO, @"packedVerified": @NO,
                     @"width": @(w), @"height": @(h), @"pitch": @(pitch), @"packedPitch": @(row)} mutableCopy];
    NSDictionary *properties = @{(__bridge NSString *)kIOSurfaceWidth: @(w),
        (__bridge NSString *)kIOSurfaceHeight: @(h), (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfaceBytesPerRow: @(pitch), (__bridge NSString *)kIOSurfaceAllocSize: @(bytes),
        (__bridge NSString *)kIOSurfacePixelFormat: @(0x42475241)};
    IOSurfaceRef raw = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (!raw) return result;
    @try {
        if (IOSurfaceGetBytesPerRow(raw) != pitch || IOSurfaceGetAllocSize(raw) != bytes ||
            IOSurfaceGetPlaneCount(raw) || !IOSurfaceGetBaseAddress(raw) || IOSurfaceLock(raw, 0, nullptr))
            return result;
        std::memset(IOSurfaceGetBaseAddress(raw), 0x69, bytes);
        if (IOSurfaceUnlock(raw, 0, nullptr)) return result;
        result[@"stage"] = @"import";
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                      width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        d.allowGPUOptimizedContents = NO;
        auto image = [device newTextureWithDescriptor:d iosurface:raw plane:0];
        if (!image || image.device != device || !image.iosurface || !CFEqual(image.iosurface, raw) ||
            image.iosurfacePlane || image.width != w || image.height != h) return result;
        result[@"stage"] = @"clear";
        auto queue = [device newCommandQueue];
        if (!finish(clear(queue, image), result)) return result;
        result[@"stage"] = @"readback";
        if (IOSurfaceLock(raw, kIOSurfaceLockReadOnly, nullptr)) return result;
        const auto *pixels = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(raw));
        size_t errors = 0, changed = 0;
        for (size_t y = 0; y < h; ++y) {
            for (size_t x = 0; x < row; ++x) errors += pixels[y*pitch+x] != ((x & 2) ? 255 : 0);
            for (size_t x = row; x < pitch; ++x) changed += pixels[y*pitch+x] != 0x69;
        }
        result[@"mismatchedBytes"] = @(errors);
        result[@"checkedPixels"] = @(w*h);
        result[@"paddingChanges"] = @(changed);
        if (IOSurfaceUnlock(raw, kIOSurfaceLockReadOnly, nullptr) || errors || changed) return result;
        result[@"verified"] = @YES;
        result[@"stage"] = @"pack";
        auto buffer = [device newBufferWithLength:packed + padding*2 options:MTLResourceStorageModeShared];
        auto labels = [device newBufferWithLength:padding*h options:MTLResourceStorageModeShared];
        if (!buffer || buffer.device != device || !buffer.contents || buffer.length != packed + padding*2)
            return result;
        if (!labels || labels.device != device || !labels.contents || labels.length != padding*h) return result;
        for (size_t y = 0; y < h; ++y)
            std::memset(static_cast<uint8_t *>(labels.contents) + y*padding, y+1, 4);
        std::memset(buffer.contents, 0xa5, buffer.length);
        auto command = [queue commandBuffer];
        auto blit = [command blitCommandEncoder];
        if (!blit) return result;
        [blit copyFromBuffer:labels sourceOffset:0 sourceBytesPerRow:padding sourceBytesPerImage:0
            sourceSize:MTLSizeMake(1,h,1) toTexture:image destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0,0,0)];
        [blit copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
            sourceSize:MTLSizeMake(w,h,1) toBuffer:buffer destinationOffset:padding
            destinationBytesPerRow:row destinationBytesPerImage:0];
        [blit endEncoding];
        if (!finish(command, result)) return result;
        const auto *p = static_cast<const uint8_t *>(buffer.contents);
        size_t guards = 0;
        for (size_t i = 0; i < padding; ++i)
            guards += (p[i] != 0xa5) + (p[padding+packed+i] != 0xa5);
        for (size_t y = 0; y < h; ++y)
            for (size_t x = 0; x < row; ++x)
                errors += p[padding+y*row+x] != (x < 4 ? y+1 : (x & 2) ? 255u : 0u);
        result[@"packedGuardChanges"] = @(guards);
        result[@"packedMismatchedBytes"] = @(errors);
        result[@"packedVerified"] = @(!errors && !guards);
        if (!errors && !guards) result[@"stage"] = @"verified";
        return result;
    } @finally {
        CFRelease(raw);
    }
}

namespace {
struct Image {
    unsigned side, row;
    IOSurfaceRef create() const CF_RETURNS_RETAINED {
        NSDictionary *properties = @{(__bridge NSString *)kIOSurfaceWidth: @(side),
            (__bridge NSString *)kIOSurfaceHeight: @(side), (__bridge NSString *)kIOSurfaceBytesPerElement: @8,
            (__bridge NSString *)kIOSurfaceBytesPerRow: @(row), (__bridge NSString *)kIOSurfaceAllocSize: @(row*side),
            (__bridge NSString *)kIOSurfacePixelFormat: @(0x52476841u)};
        return IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    }
    bool valid(IOSurfaceRef surface) const {
        return surface && IOSurfaceGetBaseAddress(surface) && IOSurfaceGetWidth(surface) == side &&
            IOSurfaceGetHeight(surface) == side && IOSurfaceGetPlaneCount(surface) == 0 &&
            IOSurfaceGetPixelFormat(surface) == 0x52476841u && IOSurfaceGetBytesPerElement(surface) == 8 &&
            IOSurfaceGetBytesPerRow(surface) == row && IOSurfaceGetAllocSize(surface) >= row*side;
    }
    id<MTLTexture> bind(id<MTLDevice> device, IOSurfaceRef surface, bool target) const {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                    width:side height:side mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = target ? MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget : MTLTextureUsageShaderRead;
        auto t = [device newTextureWithDescriptor:td iosurface:surface plane:0];
        return t && t.device == device && t.iosurface && CFEqual(t.iosurface,surface) && !t.iosurfacePlane &&
               t.width == side && t.height == side && t.pixelFormat == td.pixelFormat ? t : nil;
    }
};
enum Pattern { Solid, Hollow, Core, Fraction, SourceOver, LinearOver };
struct Pixel { __fp16 r, g, b, a; };
static_assert(sizeof(Pixel) == 8);

Pixel source(unsigned side, unsigned x, unsigned y, Pattern pattern)
{
    if (pattern == SourceOver || pattern == LinearOver) {
        // Asymmetric 2x2 pattern. Every RGB component is premultiplied.
        constexpr Pixel texels[] = {
            {.125, .0625, 0, .25}, {.25, .125, .375, .5},
            {.0625, .375, .1875, .5}, {.375, .25, .5, .75}
        };
        return texels[2*(y&1)+(x&1)];
    }
    const auto mid = side/2;
    const bool center = x >= mid-4 && x < mid+4 && y >= mid-4 && y < mid+4;
    if ((pattern == Hollow && center) || (pattern == Core && !center)) return {};
    const float a = pattern == Fraction ? .25f : 1.f;
    return {__fp16(a*(x < mid ? .5f : .75f)), __fp16(a*(y < mid ? .25f : .375f)), __fp16(a*.125f), __fp16(a)};
}

// Exactly 2x enlargement. Each center lies 1/4 texel from the nearest
// center along each axis, including clamp-to-edge at the outer pixels.
Pixel overPixel(unsigned side, unsigned x, unsigned y, bool linear)
{
    auto neighbor = [&](unsigned i) {
        return i&1 ? (i/2+1 < side ? i/2+1 : i/2) : (i/2 ? i/2-1 : 0);
    };
    const auto p = source(side,x/2,y/2,SourceOver);
    const auto q = source(side,neighbor(x),y/2,SourceOver);
    const auto r = source(side,x/2,neighbor(y),SourceOver);
    const auto t = source(side,neighbor(x),neighbor(y),SourceOver);
    auto sample = [&](float a, float b, float c, float d) {
        return linear ? (9*a + 3*b + 3*c + d)/16 : a;
    };
    const auto alpha = sample(p.a,q.a,r.a,t.a);
    const float inv = 1-alpha;
    return {__fp16(sample(p.r,q.r,r.r,t.r) + .5f*inv),
            __fp16(sample(p.g,q.g,r.g,t.g) + .25f*inv),
            __fp16(sample(p.b,q.b,r.b,t.b) + .125f*inv), __fp16(alpha + .5f*inv)};
}

// An alpha-only context tests the same center separately from the full RGhA comparison.
int centerAlpha(const uint8_t *bytes, Image shape)
{
    auto rgb = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
    auto provider = CGDataProviderCreateWithData(nullptr,bytes,shape.row*shape.side,nullptr);
    const auto info = CGBitmapInfo(kCGImageAlphaPremultipliedLast) | CGBitmapInfo(kCGBitmapFloatComponents) |
                      CGBitmapInfo(kCGBitmapByteOrder16Little);
    const auto n = shape.side;
    auto image = rgb && provider ? CGImageCreate(n,n,16,64,shape.row,rgb,info,provider,nullptr,false,
                                                 kCGRenderingIntentDefault) : nullptr;
    uint8_t alpha = 0;
    auto bitmap = CGBitmapContextCreate(&alpha,1,1,8,1,nullptr,kCGImageAlphaOnly);
    const bool ok = image && bitmap;
    if (ok) CGContextDrawImage(bitmap,CGRectMake(-.5*n,-.5*n,n,n),image);
    if (bitmap) CGContextRelease(bitmap);
    if (image) CGImageRelease(image);
    if (provider) CGDataProviderRelease(provider);
    if (rgb) CGColorSpaceRelease(rgb);
    return ok ? int(alpha != 0) : -1;
}

struct Draw {
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> first, fractional, second, over;
    id<MTLSamplerState> sampler, linear;
};
NSDictionary *readback(const Draw &draw, Image src, Image dst, Pattern mode)
{
    const bool over = mode == SourceOver || mode == LinearOver;
    NSString *name = mode == SourceOver ? @"sourceOver" : mode == LinearOver ? @"linearOver" :
                       mode == Fraction ? @"fraction" : mode == Solid ? @"solid" : mode == Core ? @"core" : @"hollow";
    NSMutableDictionary *row = [@{@"stage": @"surface", @"verified": @NO, @"pattern": name, @"srcSide": @(src.side),
                  @"srcPitch": @(src.row), @"side": @(dst.side), @"pitch": @(dst.row)} mutableCopy];
    auto input = src.create(), target = dst.create();
    @try {
        if (!src.valid(input) || !dst.valid(target) || (over && dst.side != 2*src.side)) return row;
        row[@"stage"] = @"initialize";
        if (IOSurfaceLock(input,0,nullptr)) return row;
        auto *in = static_cast<uint8_t *>(IOSurfaceGetBaseAddress(input));
        std::memset(in,0x5a,src.row*src.side);
        for (unsigned y=0; y<src.side; ++y) for (unsigned x=0; x<src.side; ++x) {
            auto p = source(src.side,x,y,mode);
            std::memcpy(in+y*src.row+x*8,&p,8);
        }
        if (IOSurfaceUnlock(input,0,nullptr) || IOSurfaceLock(target,0,nullptr)) return row;
        // Poison the destination, including padding. Only the GPU may produce the expected colors.
        std::memset(IOSurfaceGetBaseAddress(target),0xa5,dst.row*dst.side);
        if (IOSurfaceUnlock(target,0,nullptr)) return row;
        row[@"stage"] = @"source-import";
        auto sample = src.bind(draw.queue.device,input,false);
        if (!sample) return row;
        row[@"stage"] = @"target-import";
        auto output = dst.bind(draw.queue.device,target,true);
        if (!output) return row;
        row[@"stage"] = @"encode";
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        auto color = pass.colorAttachments[0];
        color.texture = output;
        color.loadAction = MTLLoadActionClear;
        color.clearColor = MTLClearColorMake(0,0,0,mode == Fraction || over ? .5 : 0);
        color.storeAction = MTLStoreActionStore;
        auto cmd = [draw.queue commandBuffer];
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) return row;
        [enc setRenderPipelineState:mode == Fraction ? draw.fractional : draw.first];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc setRenderPipelineState:over ? draw.over : draw.second];
        [enc setFragmentTexture:sample atIndex:0];
        [enc setFragmentSamplerState:mode == LinearOver ? draw.linear : draw.sampler atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        row[@"stage"] = @"completion";
        auto finished = dispatch_semaphore_create(0);
        [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(finished); }];
        [cmd commit];
        // The device process has a 120 s watchdog. Never release an in-flight IOSurface on timeout.
        dispatch_semaphore_wait(finished,DISPATCH_TIME_FOREVER);
        row[@"commandStatus"] = @(cmd.status);
        row[@"commandError"] = @(cmd.error.code);
        if (cmd.status != MTLCommandBufferStatusCompleted || cmd.error) return row;
        row[@"stage"] = @"readback";
        if (IOSurfaceLock(target,kIOSurfaceLockReadOnly,nullptr)) return row;
        auto *out = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(target));
        unsigned mismatches = 0, alphaErrors = 0, nonzero = 0, padding = 0;
        uint16_t rawCenterBits = 0;
        bool rawCenter = false;
        auto nearest = [&](unsigned i) { return (2*i+1)*src.side/(2*dst.side); };
        for (unsigned y=0; y<dst.side; ++y) {
            for (unsigned x=0; x<dst.side; ++x) {
                Pixel p;
                std::memcpy(&p,out+y*dst.row+x*8,8);
                auto want = over ? overPixel(src.side,x,y,mode == LinearOver) :
                                   source(src.side,nearest(x),nearest(y),mode);
                // The original fraction case uses (One, Zero) for RGB;
                // alpha is .25 + .5*(1-.25), exactly 0x3900 in binary16.
                if (mode == Fraction) want.a = .625;
                mismatches += std::memcmp(&p,&want,8) != 0;
                alphaErrors += p.a != want.a;
                nonzero += p.a > 0;
                if (x == dst.side/2 && y == dst.side/2) {
                    rawCenter = p.a > 0;
                    std::memcpy(&rawCenterBits,&p.a,sizeof(rawCenterBits));
                }
            }
            for (unsigned x=dst.side*8; x<dst.row; ++x) padding += out[y*dst.row+x] != 0xa5;
        }
        const int cg = centerAlpha(out,dst);
        if (IOSurfaceUnlock(target,kIOSurfaceLockReadOnly,nullptr)) return row;
        const bool ok = !mismatches && !padding && cg == int(mode != Hollow);
        [row addEntriesFromDictionary:@{@"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
            @"mismatchedPixels": @(mismatches), @"alphaErrors": @(alphaErrors), @"nonzeroAlpha": @(nonzero),
            @"paddingChanges": @(padding), @"rawCenter": @(rawCenter), @"cgCenter": @(cg),
            @"expectedCenter": @(mode != Hollow), @"centerHalfBits": @(rawCenterBits)}];
        return row;
    } @finally {
        if (target) CFRelease(target);
        if (input) CFRelease(input);
    }
}
} // namespace

NSDictionary *rgbaCases(id<MTLDevice> device)
{
    static const uint8_t bytes[] = {
#include "SystemRGBA.inc"
    };
    auto rows = [NSMutableArray array];
    NSMutableDictionary *report = [@{@"stage": @"library", @"verified": @NO, @"cases": rows} mutableCopy];
    NSError *error = nil;
    auto data = dispatch_data_create(bytes,sizeof(bytes),nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib = [device newLibraryWithData:data error:&error];
    if (!lib || lib.device != device) { report[@"errorCode"] = @(error.code); return report; }
    report[@"stage"] = @"pipeline";
    auto vs = [lib newFunctionWithName:@"pixelVS"];
    if (!vs) return report;
    Draw draw{};
    NSString *functions[] = {@"initRGB", @"initFractionRGB", @"sampleHalf"};
    for (unsigned i=0; i<3; ++i) {
        const bool blend = i == 2;
        auto pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = vs;
        pd.fragmentFunction = [lib newFunctionWithName:functions[i]];
        if (!pd.fragmentFunction) return report;
        auto rt = pd.colorAttachments[0];
        rt.pixelFormat = MTLPixelFormatRGBA16Float;
        rt.writeMask = blend ? MTLColorWriteMaskAll : MTLColorWriteMaskRed|MTLColorWriteMaskGreen|MTLColorWriteMaskBlue;
        rt.blendingEnabled = blend;
        rt.sourceRGBBlendFactor = rt.sourceAlphaBlendFactor = MTLBlendFactorOne;
        rt.destinationRGBBlendFactor = MTLBlendFactorZero;
        rt.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        auto pso = [device newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!pso) { report[@"errorCode"] = @(error.code); report[@"pipeline"] = @(i); return report; }
        if (blend) draw.second = pso;
        else if (i) draw.fractional = pso;
        else draw.first = pso;
    }
    report[@"stage"] = @"resources";
    auto sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    draw.sampler = [device newSamplerStateWithDescriptor:sd];
    draw.queue = [device newCommandQueue];
    if (!draw.queue || !draw.sampler) return report;
    const Image small{130,1088}, large{204,1664}, packed{204,1632};
    struct Pair { Image src, dst; };
    constexpr Pattern modes[] = {Solid,Hollow,Core,Fraction};
    bool ok = true;
    for (const auto &pair : {Pair{small,small},Pair{small,large},Pair{large,packed},Pair{large,large}})
        for (auto mode : modes) @autoreleasepool {
            auto row = readback(draw,pair.src,pair.dst,mode);
            [rows addObject:row];
            if (![row[@"verified"] boolValue]) {
                ok = false;
                if (![row[@"stage"] isEqualToString:@"compare"]) {
                    report[@"stage"] = row[@"stage"];
                    return report;
                }
            }
        }
    // Append four cases after the original sixteen, retaining their exact
    // order and verdict. A new pipeline failure leaves the earlier rows intact.
    report[@"stage"] = @"over-pipeline";
    auto pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vs;
    pd.fragmentFunction = [lib newFunctionWithName:@"sampleOver"];
    if (!pd.fragmentFunction) return report;
    auto rt = pd.colorAttachments[0];
    rt.pixelFormat = MTLPixelFormatRGBA16Float;
    rt.blendingEnabled = YES;
    rt.sourceRGBBlendFactor = rt.sourceAlphaBlendFactor = MTLBlendFactorOne;
    rt.destinationRGBBlendFactor = rt.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    draw.over = [device newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!draw.over) { report[@"errorCode"] = @(error.code); return report; }
    report[@"stage"] = @"over-sampler";
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    draw.linear = [device newSamplerStateWithDescriptor:sd];
    if (!draw.linear) return report;
    for (const auto &pair : {Pair{{21,192},{42,384}}, Pair{{34,320},{68,576}}})
        for (auto mode : {SourceOver,LinearOver}) @autoreleasepool {
            auto row = readback(draw,pair.src,pair.dst,mode);
            [rows addObject:row];
            if (![row[@"verified"] boolValue]) {
                ok = false;
                if (![row[@"stage"] isEqualToString:@"compare"]) {
                    report[@"stage"] = row[@"stage"];
                    return report;
                }
            }
        }
    // Case #21: Same-pass ClearLoad -> Stencil + AlphaBlocked -> Destination(FramebufferFetch)
    //           + Blend + AlphaWrite (iconservicesagent / Maps foreground pattern).
    @autoreleasepool {
        const Image shape{64, 512};
        NSMutableDictionary *row = [@{@"stage": @"pipeline", @"verified": @NO, @"pattern": @"stencilFetch",
            @"srcSide": @(shape.side), @"srcPitch": @(shape.row), @"side": @(shape.side), @"pitch": @(shape.row)} mutableCopy];
        auto quadVS = [lib newFunctionWithName:@"centerQuadVS"];
        auto fetchFS = [lib newFunctionWithName:@"fetchStencilBlend"];
        auto initFS = [lib newFunctionWithName:@"initRGB"];
        auto d1 = [MTLRenderPipelineDescriptor new];
        d1.vertexFunction = quadVS;
        d1.fragmentFunction = initFS;
        d1.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        d1.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        d1.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
        auto pso1 = quadVS && initFS ? [device newRenderPipelineStateWithDescriptor:d1 error:&error] : nil;
        auto d2 = [MTLRenderPipelineDescriptor new];
        d2.vertexFunction = vs;
        d2.fragmentFunction = fetchFS;
        d2.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        d2.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
        d2.colorAttachments[0].blendingEnabled = YES;
        d2.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        d2.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        d2.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        d2.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        d2.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
        auto pso2 = fetchFS ? [device newRenderPipelineStateWithDescriptor:d2 error:&error] : nil;
        auto dsWriteDesc = [MTLDepthStencilDescriptor new];
        dsWriteDesc.frontFaceStencil = [MTLStencilDescriptor new];
        dsWriteDesc.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
        dsWriteDesc.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
        dsWriteDesc.frontFaceStencil.readMask = 0xff;
        dsWriteDesc.frontFaceStencil.writeMask = 0xff;
        dsWriteDesc.backFaceStencil = dsWriteDesc.frontFaceStencil;
        auto dsWrite = [device newDepthStencilStateWithDescriptor:dsWriteDesc];
        auto dsTestDesc = [MTLDepthStencilDescriptor new];
        dsTestDesc.frontFaceStencil = [MTLStencilDescriptor new];
        dsTestDesc.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
        dsTestDesc.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
        dsTestDesc.frontFaceStencil.readMask = 0xff;
        dsTestDesc.frontFaceStencil.writeMask = 0;
        dsTestDesc.backFaceStencil = dsTestDesc.frontFaceStencil;
        auto dsTest = [device newDepthStencilStateWithDescriptor:dsTestDesc];
        auto sdTex = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8
                                                                        width:shape.side height:shape.side mipmapped:NO];
        sdTex.storageMode = MTLStorageModePrivate;
        sdTex.usage = MTLTextureUsageRenderTarget;
        auto stencilTex = [device newTextureWithDescriptor:sdTex];
        IOSurfaceRef target = shape.create();
        @try {
            if (pso1 && pso2 && dsWrite && dsTest && stencilTex && shape.valid(target)) {
                row[@"stage"] = @"initialize";
                if (!IOSurfaceLock(target, 0, nullptr)) {
                    std::memset(IOSurfaceGetBaseAddress(target), 0xa5, shape.row * shape.side);
                    if (!IOSurfaceUnlock(target, 0, nullptr)) {
                        row[@"stage"] = @"target-import";
                        auto output = shape.bind(device, target, true);
                        if (output) {
                            row[@"stage"] = @"encode";
                            auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
                            pass.colorAttachments[0].texture = output;
                            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
                            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                            pass.stencilAttachment.texture = stencilTex;
                            pass.stencilAttachment.loadAction = MTLLoadActionClear;
                            pass.stencilAttachment.clearStencil = 0;
                            pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
                            auto cmd = [draw.queue commandBuffer];
                            auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
                            if (enc) {
                                [enc setRenderPipelineState:pso1];
                                [enc setDepthStencilState:dsWrite];
                                [enc setStencilReferenceValue:1];
                                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                                [enc setRenderPipelineState:pso2];
                                [enc setDepthStencilState:dsTest];
                                [enc setStencilReferenceValue:1];
                                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                [enc endEncoding];
                                row[@"stage"] = @"completion";
                                auto finished = dispatch_semaphore_create(0);
                                [cmd addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(finished); }];
                                [cmd commit];
                                dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
                                row[@"commandStatus"] = @(cmd.status);
                                row[@"commandError"] = @(cmd.error.code);
                                if (cmd.status == MTLCommandBufferStatusCompleted && !cmd.error) {
                                    row[@"stage"] = @"readback";
                                    if (!IOSurfaceLock(target, kIOSurfaceLockReadOnly, nullptr)) {
                                        const auto *out = static_cast<const uint8_t *>(IOSurfaceGetBaseAddress(target));
                                        unsigned mismatches = 0, alphaErrors = 0, nonzero = 0, padding = 0;
                                        uint16_t rawCenterBits = 0;
                                        bool rawCenter = false;
                                        const Pixel inside{__fp16(0.625f), __fp16(0.3125f), __fp16(0.15625f), __fp16(0.75f)};
                                        const Pixel outside{};
                                        for (unsigned y = 0; y < shape.side; ++y) {
                                            for (unsigned x = 0; x < shape.side; ++x) {
                                                Pixel p;
                                                std::memcpy(&p, out + y * shape.row + x * 8, 8);
                                                const bool inCenter = x >= 16 && x < 48 && y >= 16 && y < 48;
                                                const Pixel &want = inCenter ? inside : outside;
                                                mismatches += std::memcmp(&p, &want, 8) != 0;
                                                alphaErrors += p.a != want.a;
                                                nonzero += p.a > 0;
                                                if (x == shape.side / 2 && y == shape.side / 2) {
                                                    rawCenter = p.a > 0;
                                                    std::memcpy(&rawCenterBits, &p.a, sizeof(rawCenterBits));
                                                }
                                            }
                                            for (unsigned x = shape.side * 8; x < shape.row; ++x)
                                                padding += out[y * shape.row + x] != 0xa5;
                                        }
                                        const int cg = centerAlpha(out, shape);
                                        if (!IOSurfaceUnlock(target, kIOSurfaceLockReadOnly, nullptr)) {
                                            const bool passOk = !mismatches && !padding && cg == 1;
                                            [row addEntriesFromDictionary:@{
                                                @"stage": passOk ? @"verified" : @"compare", @"verified": @(passOk),
                                                @"mismatchedPixels": @(mismatches), @"alphaErrors": @(alphaErrors),
                                                @"nonzeroAlpha": @(nonzero), @"paddingChanges": @(padding),
                                                @"rawCenter": @(rawCenter), @"cgCenter": @(cg),
                                                @"expectedCenter": @YES, @"centerHalfBits": @(rawCenterBits)
                                            }];
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } @finally {
            if (target) CFRelease(target);
        }
        [rows addObject:row];
        if (![row[@"verified"] boolValue]) {
            ok = false;
            if (![row[@"stage"] isEqualToString:@"compare"]) {
                report[@"stage"] = row[@"stage"];
                return report;
            }
        }
    }
    report[@"stage"] = ok ? @"verified" : @"compare";
    report[@"verified"] = @(ok);
    return report;
}

NSDictionary *rgba(id<MTLDevice> device)
{
    NSMutableDictionary *report = [rgbaCases(device) mutableCopy];
    const bool ok = [report[@"verified"] boolValue];
    if (!ok && ![report[@"stage"] isEqualToString:@"compare"]) return report;
    report[@"glassProbe"] = glassProbe(device);
    const bool glassOk = [report[@"glassProbe"][@"verified"] boolValue];
    const bool allOk = ok && glassOk;
    report[@"stage"] = allOk ? @"verified" : (ok ? @"glassProbe" : @"compare");
    report[@"verified"] = @(allOk);
    return report;
}

namespace {
struct DepthParams {
    float z;
    float pad[3];
    float color[4];
};
static_assert(sizeof(DepthParams) == 32);

NSDictionary *probeRG16Uint(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> lib)
{
    constexpr unsigned side = 64;
    NSMutableDictionary *row = [@{@"stage": @"pipeline", @"verified": @NO} mutableCopy];
    NSError *error = nil;
    auto vs = [lib newFunctionWithName:@"pixelVS"];
    auto writeFS = [lib newFunctionWithName:@"writeRG16Uint"];
    auto sampleFS = [lib newFunctionWithName:@"sampleRG16Uint"];
    if (!vs || !writeFS || !sampleFS) return row;

    auto wd = [MTLRenderPipelineDescriptor new];
    wd.vertexFunction = vs;
    wd.fragmentFunction = writeFS;
    wd.colorAttachments[0].pixelFormat = MTLPixelFormatRG16Uint;
    auto writePSO = [device newRenderPipelineStateWithDescriptor:wd error:&error];
    auto sd = [MTLRenderPipelineDescriptor new];
    sd.vertexFunction = vs;
    sd.fragmentFunction = sampleFS;
    sd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto samplePSO = [device newRenderPipelineStateWithDescriptor:sd error:&error];
    if (!writePSO || !samplePSO) { row[@"errorCode"] = @(error.code); return row; }

    row[@"stage"] = @"textures";
    auto utd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Uint
                                                                  width:side height:side mipmapped:NO];
    utd.storageMode = MTLStorageModeShared;
    utd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto uTex = [device newTextureWithDescriptor:utd];
    auto ctd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                  width:side height:side mipmapped:NO];
    ctd.storageMode = MTLStorageModeShared;
    ctd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto cTex = [device newTextureWithDescriptor:ctd];
    if (!uTex || !cTex) return row;

    row[@"stage"] = @"encode";
    auto cmd = [queue commandBuffer];
    {
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = uTex;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) return row;
        [enc setRenderPipelineState:writePSO];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
    {
        auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = cTex;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) return row;
        [enc setRenderPipelineState:samplePSO];
        [enc setFragmentTexture:uTex atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
    }
    row[@"stage"] = @"completion";
    if (!finish(cmd, row)) return row;

    row[@"stage"] = @"readback";
    std::vector<uint16_t> raw(side * side * 2, 0);
    [uTex getBytes:raw.data() bytesPerRow:side * 4 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0];
    std::vector<uint8_t> sampled(side * side * 4, 0);
    [cTex getBytes:sampled.data() bytesPerRow:side * 4 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0];
    unsigned writeErr = 0, sampleErr = 0;
    for (unsigned y = 0; y < side; ++y) {
        for (unsigned x = 0; x < side; ++x) {
            const uint16_t want0 = uint16_t((x << 8) | (y + 13u));
            const uint16_t want1 = uint16_t((y << 8) | (x + 37u));
            const size_t idx = (y * side + x) * 2;
            writeErr += (raw[idx] != want0 || raw[idx + 1] != want1);
            const uint8_t wantR = uint8_t(x);
            const uint8_t wantG = uint8_t(y);
            const uint8_t wantB = uint8_t(((y + 13u) ^ (x + 37u)) & 255u);
            const size_t cidx = (y * side + x) * 4;
            sampleErr += (sampled[cidx + 0] != wantB || sampled[cidx + 1] != wantG ||
                          sampled[cidx + 2] != wantR || sampled[cidx + 3] != 255u);
        }
    }
    const bool ok = !writeErr && !sampleErr;
    [row addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
        @"writeMismatches": @(writeErr), @"sampleMismatches": @(sampleErr),
        @"checkedPixels": @(side * side)
    }];
    return row;
}

NSDictionary *probeBGRAFetch(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> lib)
{
    constexpr unsigned side = 64;
    NSMutableDictionary *row = [@{@"stage": @"pipeline", @"verified": @NO} mutableCopy];
    NSError *error = nil;
    auto vs = [lib newFunctionWithName:@"pixelVS"];
    auto quadVS = [lib newFunctionWithName:@"centerQuadVS"];
    auto initFS = [lib newFunctionWithName:@"bgraInitCenter"];
    auto fetchFS = [lib newFunctionWithName:@"bgraFetchSwap"];
    if (!vs || !quadVS || !initFS || !fetchFS) return row;

    auto d1 = [MTLRenderPipelineDescriptor new];
    d1.vertexFunction = quadVS;
    d1.fragmentFunction = initFS;
    d1.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto pso1 = [device newRenderPipelineStateWithDescriptor:d1 error:&error];
    auto d2 = [MTLRenderPipelineDescriptor new];
    d2.vertexFunction = vs;
    d2.fragmentFunction = fetchFS;
    d2.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    auto pso2 = [device newRenderPipelineStateWithDescriptor:d2 error:&error];
    if (!pso1 || !pso2) { row[@"errorCode"] = @(error.code); return row; }

    row[@"stage"] = @"textures";
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                 width:side height:side mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto tex = [device newTextureWithDescriptor:td];
    if (!tex) return row;

    row[@"stage"] = @"encode";
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = tex;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(64.0 / 255.0, 128.0 / 255.0, 192.0 / 255.0, 1.0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto cmd = [queue commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) return row;
    [enc setRenderPipelineState:pso1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc setRenderPipelineState:pso2];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    row[@"stage"] = @"completion";
    if (!finish(cmd, row)) return row;

    row[@"stage"] = @"readback";
    std::vector<uint8_t> pixels(side * side * 4, 0);
    [tex getBytes:pixels.data() bytesPerRow:side * 4 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0];
    unsigned mismatches = 0, maxDiff = 0;
    for (unsigned y = 0; y < side; ++y) {
        for (unsigned x = 0; x < side; ++x) {
            const bool center = x >= 16 && x < 48 && y >= 16 && y < 48;
            const uint8_t want[4] = {
                uint8_t(center ? 64 : 128), uint8_t(center ? 48 : 80),
                uint8_t(center ? 96 : 192), 255u
            };
            const size_t idx = (y * side + x) * 4;
            bool bad = false;
            for (unsigned c = 0; c < 4; ++c) {
                const unsigned diff = unsigned(std::abs(int(pixels[idx + c]) - int(want[c])));
                if (diff > maxDiff) maxDiff = diff;
                if (diff > 1) bad = true;
            }
            mismatches += bad;
        }
    }
    const bool ok = !mismatches;
    [row addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
        @"mismatchedPixels": @(mismatches), @"maxChannelDiff": @(maxDiff),
        @"checkedPixels": @(side * side)
    }];
    return row;
}

NSDictionary *probeMipmaps(id<MTLDevice> device, id<MTLCommandQueue> queue)
{
    constexpr unsigned side = 64;
    NSMutableDictionary *row = [@{@"stage": @"resources", @"verified": @NO} mutableCopy];
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                 width:side height:side mipmapped:YES];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto mipTex = [device newTextureWithDescriptor:td];
    auto srcBuf = [device newBufferWithLength:side * side * 4 options:MTLResourceStorageModeShared];
    auto mip1Buf = [device newBufferWithLength:(side / 2) * (side / 2) * 4 options:MTLResourceStorageModeShared];
    auto mip2Buf = [device newBufferWithLength:(side / 4) * (side / 4) * 4 options:MTLResourceStorageModeShared];
    if (!mipTex || !srcBuf || !mip1Buf || !mip2Buf) return row;

    auto *src = static_cast<uint8_t *>(srcBuf.contents);
    for (unsigned y = 0; y < side; ++y) {
        for (unsigned x = 0; x < side; ++x) {
            const unsigned qx = (x >> 1) & 1u, qy = (y >> 1) & 1u;
            const unsigned base = 40u + 40u * qx + 80u * qy;
            const size_t idx = (y * side + x) * 4;
            src[idx + 0] = uint8_t(base);
            src[idx + 1] = uint8_t(base + 40u);
            src[idx + 2] = uint8_t(base + 80u);
            src[idx + 3] = 255u;
        }
    }
    std::memset(mip1Buf.contents, 0x5a, mip1Buf.length);
    std::memset(mip2Buf.contents, 0x5a, mip2Buf.length);

    row[@"stage"] = @"encode";
    auto cmd = [queue commandBuffer];
    auto blit = [cmd blitCommandEncoder];
    if (!blit) return row;
    [blit copyFromBuffer:srcBuf sourceOffset:0 sourceBytesPerRow:side * 4 sourceBytesPerImage:0
              sourceSize:MTLSizeMake(side, side, 1) toTexture:mipTex destinationSlice:0 destinationLevel:0
       destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit generateMipmapsForTexture:mipTex];
    [blit copyFromTexture:mipTex sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(side / 2, side / 2, 1) toBuffer:mip1Buf destinationOffset:0
   destinationBytesPerRow:(side / 2) * 4 destinationBytesPerImage:0];
    [blit copyFromTexture:mipTex sourceSlice:0 sourceLevel:2 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(side / 4, side / 4, 1) toBuffer:mip2Buf destinationOffset:0
   destinationBytesPerRow:(side / 4) * 4 destinationBytesPerImage:0];
    [blit endEncoding];

    row[@"stage"] = @"completion";
    if (!finish(cmd, row)) return row;

    row[@"stage"] = @"readback";
    const auto *m1 = static_cast<const uint8_t *>(mip1Buf.contents);
    const auto *m2 = static_cast<const uint8_t *>(mip2Buf.contents);
    unsigned err1 = 0, err2 = 0, maxDiff = 0;
    for (unsigned y = 0; y < side / 2; ++y) {
        for (unsigned x = 0; x < side / 2; ++x) {
            const unsigned base = 40u + 40u * (x & 1u) + 80u * (y & 1u);
            const uint8_t want[4] = {uint8_t(base), uint8_t(base + 40u), uint8_t(base + 80u), 255u};
            const size_t idx = (y * (side / 2) + x) * 4;
            bool bad = false;
            for (unsigned c = 0; c < 4; ++c) {
                const unsigned diff = unsigned(std::abs(int(m1[idx + c]) - int(want[c])));
                if (diff > maxDiff) maxDiff = diff;
                if (diff > 1) bad = true;
            }
            err1 += bad;
        }
    }
    for (unsigned i = 0; i < (side / 4) * (side / 4); ++i) {
        const uint8_t want[4] = {100u, 140u, 180u, 255u};
        bool bad = false;
        for (unsigned c = 0; c < 4; ++c) {
            const unsigned diff = unsigned(std::abs(int(m2[i * 4 + c]) - int(want[c])));
            if (diff > maxDiff) maxDiff = diff;
            if (diff > 1) bad = true;
        }
        err2 += bad;
    }
    const bool ok = !err1 && !err2;
    [row addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
        @"mip1Mismatches": @(err1), @"mip2Mismatches": @(err2),
        @"maxChannelDiff": @(maxDiff)
    }];
    return row;
}

NSDictionary *probeDepth32Stencil8(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> lib)
{
    constexpr unsigned side = 64;
    NSMutableDictionary *row = [@{@"stage": @"pipeline", @"verified": @NO} mutableCopy];
    NSError *error = nil;
    auto fullVS = [lib newFunctionWithName:@"depthFullVS"];
    auto centerVS = [lib newFunctionWithName:@"depthCenterVS"];
    auto solidFS = [lib newFunctionWithName:@"depthSolidFS"];
    if (!fullVS || !centerVS || !solidFS) return row;

    auto makePipe = [&](id<MTLFunction> v) -> id<MTLRenderPipelineState> {
        auto pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = v;
        pd.fragmentFunction = solidFS;
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        return [device newRenderPipelineStateWithDescriptor:pd error:&error];
    };
    auto psoCenter = makePipe(centerVS);
    auto psoFull = makePipe(fullVS);
    if (!psoCenter || !psoFull) { row[@"errorCode"] = @(error.code); return row; }

    auto ds1d = [MTLDepthStencilDescriptor new];
    ds1d.depthCompareFunction = MTLCompareFunctionLess;
    ds1d.depthWriteEnabled = YES;
    ds1d.frontFaceStencil = [MTLStencilDescriptor new];
    ds1d.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
    ds1d.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    ds1d.frontFaceStencil.readMask = 0xff;
    ds1d.frontFaceStencil.writeMask = 0xff;
    ds1d.backFaceStencil = ds1d.frontFaceStencil;
    auto dsWrite = [device newDepthStencilStateWithDescriptor:ds1d];

    auto ds2d = [MTLDepthStencilDescriptor new];
    ds2d.depthCompareFunction = MTLCompareFunctionLess;
    ds2d.depthWriteEnabled = YES;
    auto dsDepthOnly = [device newDepthStencilStateWithDescriptor:ds2d];

    auto ds3d = [MTLDepthStencilDescriptor new];
    ds3d.depthCompareFunction = MTLCompareFunctionLess;
    ds3d.depthWriteEnabled = NO;
    ds3d.frontFaceStencil = [MTLStencilDescriptor new];
    ds3d.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
    ds3d.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationKeep;
    ds3d.frontFaceStencil.readMask = 0xff;
    ds3d.frontFaceStencil.writeMask = 0;
    ds3d.backFaceStencil = ds3d.frontFaceStencil;
    auto dsTest = [device newDepthStencilStateWithDescriptor:ds3d];
    if (!dsWrite || !dsDepthOnly || !dsTest) return row;

    row[@"stage"] = @"textures";
    auto ctd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                  width:side height:side mipmapped:NO];
    ctd.storageMode = MTLStorageModeShared;
    ctd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto colorTex = [device newTextureWithDescriptor:ctd];
    auto dstd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                   width:side height:side mipmapped:NO];
    dstd.storageMode = MTLStorageModePrivate;
    dstd.usage = MTLTextureUsageRenderTarget;
    auto dsTex = [device newTextureWithDescriptor:dstd];
    auto zBuf = [device newBufferWithLength:side * side * 4 options:MTLResourceStorageModeShared];
    auto sBuf = [device newBufferWithLength:side * side options:MTLResourceStorageModeShared];
    if (!colorTex || !dsTex || !zBuf || !sBuf) return row;
    std::memset(zBuf.contents, 0, zBuf.length);
    std::memset(sBuf.contents, 0xff, sBuf.length);

    row[@"stage"] = @"encode";
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = colorTex;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.depthAttachment.texture = dsTex;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.clearDepth = 1.0;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.texture = dsTex;
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.stencilAttachment.clearStencil = 0;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;

    auto cmd = [queue commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) return row;
    const DepthParams p1{0.25f, {0, 0, 0}, {1.0f, 0.0f, 0.0f, 1.0f}};
    const DepthParams p2{0.50f, {0, 0, 0}, {0.0f, 1.0f, 0.0f, 1.0f}};
    const DepthParams p3{0.10f, {0, 0, 0}, {0.0f, 0.0f, 1.0f, 1.0f}};
    [enc setRenderPipelineState:psoCenter];
    [enc setDepthStencilState:dsWrite];
    [enc setStencilReferenceValue:5];
    [enc setVertexBytes:&p1 length:sizeof(p1) atIndex:0];
    [enc setFragmentBytes:&p1 length:sizeof(p1) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];

    [enc setRenderPipelineState:psoFull];
    [enc setDepthStencilState:dsDepthOnly];
    [enc setVertexBytes:&p2 length:sizeof(p2) atIndex:0];
    [enc setFragmentBytes:&p2 length:sizeof(p2) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    [enc setDepthStencilState:dsTest];
    [enc setStencilReferenceValue:5];
    [enc setVertexBytes:&p3 length:sizeof(p3) atIndex:0];
    [enc setFragmentBytes:&p3 length:sizeof(p3) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    auto blit = [cmd blitCommandEncoder];
    if (!blit) return row;
    [blit copyFromTexture:dsTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(side, side, 1) toBuffer:zBuf destinationOffset:0
   destinationBytesPerRow:side * 4 destinationBytesPerImage:0 options:MTLBlitOptionDepthFromDepthStencil];
    [blit copyFromTexture:dsTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(side, side, 1) toBuffer:sBuf destinationOffset:0
   destinationBytesPerRow:side destinationBytesPerImage:0 options:MTLBlitOptionStencilFromDepthStencil];
    [blit endEncoding];

    row[@"stage"] = @"completion";
    if (!finish(cmd, row)) return row;

    row[@"stage"] = @"readback";
    std::vector<uint8_t> pixels(side * side * 4, 0);
    [colorTex getBytes:pixels.data() bytesPerRow:side * 4 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0];
    const auto *zOut = static_cast<const float *>(zBuf.contents);
    const auto *sOut = static_cast<const uint8_t *>(sBuf.contents);
    unsigned colorErr = 0, depthErr = 0, stencilErr = 0;
    for (unsigned y = 0; y < side; ++y) {
        for (unsigned x = 0; x < side; ++x) {
            const bool center = x >= 16 && x < 48 && y >= 16 && y < 48;
            const size_t i = y * side + x;
            const size_t c = i * 4;
            const uint8_t wantB = center ? 255u : 0u;
            const uint8_t wantG = center ? 0u : 255u;
            colorErr += (pixels[c + 0] != wantB || pixels[c + 1] != wantG ||
                         pixels[c + 2] != 0u || pixels[c + 3] != 255u);
            const float wantZ = center ? 0.25f : 0.50f;
            depthErr += (std::fabs(zOut[i] - wantZ) > 1e-4f);
            const uint8_t wantS = center ? 5u : 0u;
            stencilErr += (sOut[i] != wantS);
        }
    }
    const bool ok = !colorErr && !depthErr && !stencilErr;
    [row addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
        @"colorMismatches": @(colorErr), @"depthMismatches": @(depthErr),
        @"stencilMismatches": @(stencilErr), @"checkedPixels": @(side * side)
    }];
    return row;
}

NSDictionary *probeRGBA16Unorm(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> lib)
{
    constexpr unsigned side = 64;
    NSMutableDictionary *row = [@{@"stage": @"pipeline", @"verified": @NO} mutableCopy];
    NSError *error = nil;
    auto quadVS = [lib newFunctionWithName:@"centerQuadVS"];
    auto centerFS = [lib newFunctionWithName:@"rgba16UnormCenter"];
    if (!quadVS || !centerFS) return row;

    auto pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = quadVS;
    pd.fragmentFunction = centerFS;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Unorm;
    auto pso = [device newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!pso) { row[@"errorCode"] = @(error.code); return row; }

    row[@"stage"] = @"textures";
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Unorm
                                                                 width:side height:side mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto tex = [device newTextureWithDescriptor:td];
    if (!tex) return row;

    row[@"stage"] = @"encode";
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = tex;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto cmd = [queue commandBuffer];
    auto enc = [cmd renderCommandEncoderWithDescriptor:pass];
    if (!enc) return row;
    [enc setRenderPipelineState:pso];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    row[@"stage"] = @"completion";
    if (!finish(cmd, row)) return row;

    row[@"stage"] = @"readback";
    std::vector<uint16_t> out(side * side * 4, 0);
    [tex getBytes:out.data() bytesPerRow:side * 8 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:0];
    const uint16_t outer[4] = {16384u, 32768u, 49151u, 65535u};
    const uint16_t inner[4] = {8192u, 24576u, 40959u, 57343u};
    unsigned mismatches = 0, maxDiff = 0;
    for (unsigned y = 0; y < side; ++y) {
        for (unsigned x = 0; x < side; ++x) {
            const bool center = x >= 16 && x < 48 && y >= 16 && y < 48;
            const uint16_t *want = center ? inner : outer;
            const size_t idx = (y * side + x) * 4;
            bool bad = false;
            for (unsigned c = 0; c < 4; ++c) {
                const unsigned diff = unsigned(std::abs(int(out[idx + c]) - int(want[c])));
                if (diff > maxDiff) maxDiff = diff;
                if (diff > 2) bad = true;
            }
            mismatches += bad;
        }
    }
    const bool ok = !mismatches;
    [row addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare", @"verified": @(ok),
        @"mismatchedPixels": @(mismatches), @"maxChannelDiff": @(maxDiff),
        @"checkedPixels": @(side * side)
    }];
    return row;
}
} // namespace

NSDictionary *glassProbe(id<MTLDevice> device)
{
    static const uint8_t bytes[] = {
#include "SystemRGBA.inc"
    };
    NSMutableDictionary *report = [@{@"stage": @"library", @"verified": @NO} mutableCopy];
    NSError *error = nil;
    auto data = dispatch_data_create(bytes, sizeof(bytes), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib = [device newLibraryWithData:data error:&error];
    auto queue = [device newCommandQueue];
    if (!lib || lib.device != device || !queue) {
        report[@"errorCode"] = @(error.code);
        return report;
    }
    NSDictionary *rg16 = probeRG16Uint(device, queue, lib);
    NSDictionary *fetch = probeBGRAFetch(device, queue, lib);
    NSDictionary *mips = probeMipmaps(device, queue);
    NSDictionary *d32s8 = probeDepth32Stencil8(device, queue, lib);
    NSDictionary *u16 = probeRGBA16Unorm(device, queue, lib);
    const bool ok = [rg16[@"verified"] boolValue] && [fetch[@"verified"] boolValue] &&
                    [mips[@"verified"] boolValue] && [d32s8[@"verified"] boolValue] &&
                    [u16[@"verified"] boolValue];
    [report addEntriesFromDictionary:@{
        @"stage": ok ? @"verified" : @"compare",
        @"verified": @(ok),
        @"rg16Uint": rg16,
        @"bgraFetch": fetch,
        @"mipmaps": mips,
        @"depth32Stencil8": d32s8,
        @"rgba16Unorm": u16
    }];
    return report;
}

NSDictionary *drawable(id<MTLDevice> device, bool readback)
{
    constexpr NSUInteger w = 256, h = 128, row = 4*w, bytes = row*h;
    NSMutableDictionary *result = [@{@"requested": @YES, @"stage": @"layer", @"submitted": @NO,
                     @"scope": @"detached-layer", @"presentationVerified": @NO} mutableCopy];
    auto layer = [CAMetalLayer layer];
    result[@"defaultDeviceMatches"] = @(layer.device == device);
    result[@"preferredDeviceMatches"] = @(layer.preferredDevice == device);
    if (layer.device != device) layer.device = device;
    layer.framebufferOnly = !readback;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.drawableSize = CGSizeMake(w, h);
    layer.allowsNextDrawableTimeout = YES;
    if (layer.device != device) return result;
    result[@"stage"] = @"nextDrawable";
    auto frame = [layer nextDrawable];
    if (!frame || frame.layer != layer || ![frame conformsToProtocol:@protocol(CAMetalDrawable)] ||
        !frame.texture || frame.texture.device != device) return result;
    auto texture = frame.texture;
    result[@"stage"] = @"texture";
    result[@"drawableID"] = @(frame.drawableID);
    result[@"format"] = @(texture.pixelFormat);
    result[@"width"] = @(texture.width);
    result[@"height"] = @(texture.height);
    result[@"usage"] = @(texture.usage);
    result[@"storage"] = @(texture.storageMode);
    result[@"framebufferOnly"] = @(texture.framebufferOnly);
    if (texture.width != w || texture.height != h || texture.framebufferOnly != layer.framebufferOnly)
        return result;
    result[@"stage"] = @"clear";
    auto command = clear([device newCommandQueue], texture);
    if (!command) return result;
    id<MTLBuffer> copy = nil;
    if (readback) {
        result[@"stage"] = @"copy";
        copy = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        if (!copy.contents) return result;
        std::memset(copy.contents, 0x69, bytes);
        auto blit = [command blitCommandEncoder];
        if (!blit) return result;
        [blit barrierAfterQueueStages:MTLStageFragment beforeStages:MTLStageBlit];
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                 sourceSize:MTLSizeMake(w,h,1) toBuffer:copy destinationOffset:0
           destinationBytesPerRow:row destinationBytesPerImage:0];
        [blit endEncoding];
    }
    result[@"stage"] = @"present";
    auto callback = dispatch_semaphore_create(0);
    [frame addPresentedHandler:^(id<MTLDrawable>) { dispatch_semaphore_signal(callback); }];
    [command presentDrawable:frame];
    if (!finish(command, result)) return result;
    result[@"submitted"] = @YES;
    result[@"stage"] = @"retired";
    if (readback) {
        const auto *pixels = static_cast<const uint8_t *>(copy.contents);
        size_t errors = 0;
        for (NSUInteger i=0; i<bytes; ++i) errors += pixels[i] != ((i & 2) ? 255 : 0);
        result[@"checkedPixels"] = @(w*h);
        result[@"mismatchedBytes"] = @(errors);
        result[@"readbackVerified"] = @(errors == 0);
    }
    bool observed = !dispatch_semaphore_wait(callback, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
    result[@"callback"] = @(observed);
    if (observed) result[@"presentedTime"] = @(frame.presentedTime);
    return result;
}
} // namespace systemprobe
