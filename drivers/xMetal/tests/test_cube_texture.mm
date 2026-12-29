// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <array>
#include <map>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#if defined(XMETAL_APPLE_REFERENCE)
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
#else
#import "../xMetal.h"
#if defined(XMETAL_FDL)
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#import "../xMetalIOSurface.h"
#import "../xMetalRender.h"
#import "../xMetalLibrary.h"
#include "TimelineChannel.hpp"
#include "A840Context.hpp"
#endif
#import "HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (CubeTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (BOOL)measureTexture:(MTLTextureDescriptor *)d length:(NSUInteger *)length bytesPerRow:(NSUInteger *)row;
@end
#endif

namespace {
constexpr auto format = MTLPixelFormatRGBA8Unorm;
constexpr NSUInteger side = 8, faces = 6;

MTLTextureDescriptor *descriptor()
{
    auto *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:format size:side mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead;
    CHECK(d.textureType == MTLTextureTypeCube && d.depth == 1 && d.arrayLength == 1 &&
          d.sampleCount == 1 && d.mipmapLevelCount == 1 && d.resourceOptions == 0 &&
          d.allowGPUOptimizedContents && d.compressionType == MTLTextureCompressionTypeLossless);
    return d;
}

#if defined(XMETAL_APPLE_REFERENCE) || defined(XMETAL_FDL)
MTLTextureDescriptor *privateDescriptor()
{
    auto *d=[MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatR16Float size:64 mipmapped:NO];
    d.storageMode=MTLStorageModePrivate;
    d.usage=MTLTextureUsageShaderRead;
    CHECK(d.resourceOptions==0x20 && d.arrayLength==1 && d.mipmapLevelCount==1 && d.sampleCount==1);
    return d;
}
#endif

#if defined(XMETAL_APPLE_REFERENCE)
using Pixel = std::array<uint8_t, 4>;
using Face = std::array<Pixel, side * side>;
constexpr Pixel texel(NSUInteger face, NSUInteger x, NSUInteger y)
{
    return {uint8_t(17 + 30 * face), uint8_t(7 + 24 * x), uint8_t(13 + 25 * y), 255};
}

id<MTLTexture> uploadFaces(id<MTLDevice> device, bool array = false)
{
    const auto region = MTLRegionMake2D(0, 0, side, side);
    constexpr auto row = side * sizeof(Pixel);
    auto *desc=descriptor();
    if (array) { desc.textureType=MTLTextureTypeCubeArray; desc.arrayLength=2; }
    auto texture = [device newTextureWithDescriptor:desc];
    CHECK(texture && texture.textureType == desc.textureType && texture.width == side && texture.height == side &&
          texture.depth == 1 && texture.arrayLength == desc.arrayLength && texture.mipmapLevelCount == 1);
    std::array<Face, 2*faces> expected{};
    const NSUInteger count=texture.arrayLength*faces;
    for (NSUInteger face = 0; face < count; ++face) {
        for (NSUInteger y = 0; y < side; ++y)
            for (NSUInteger x = 0; x < side; ++x) expected[face][y * side + x] = texel(face, x, y);
        [texture replaceRegion:region mipmapLevel:0 slice:face withBytes:expected[face].data()
                   bytesPerRow:row bytesPerImage:sizeof(Face)];
    }
    auto cubeView = [texture newTextureViewWithPixelFormat:format];
    CHECK(cubeView && cubeView.parentTexture == texture && cubeView.textureType == texture.textureType &&
          cubeView.arrayLength == texture.arrayLength);
    for (NSUInteger face = 0; face < count; ++face) {
        auto view = [cubeView newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                   levels:NSMakeRange(0, 1) slices:NSMakeRange(face, 1)];
        CHECK(view && view.textureType == MTLTextureType2D && view.parentTexture == cubeView &&
              view.width == side && view.height == side && view.parentRelativeSlice == face);
        Face readback{};
        [texture getBytes:readback.data() bytesPerRow:row bytesPerImage:sizeof(Face)
                 fromRegion:region mipmapLevel:0 slice:face];
        CHECK(readback == expected[face]);
        readback = {};
        [view getBytes:readback.data() bytesPerRow:row fromRegion:region mipmapLevel:0];
        CHECK(readback == expected[face]);
    }
    return cubeView;
}

void sampleFaces(id<MTLDevice> device, id<MTLTexture> cube, const char *path)
{
    NSError *error = nil;
    auto *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    auto library = [device newLibraryWithURL:url error:&error];
    if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
    CHECK(library && !error);
    auto *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"cube_probe_vertex"];
    const bool array=cube.textureType==MTLTextureTypeCubeArray;
    p.fragmentFunction = [library newFunctionWithName:array ? @"cube_array_probe_fragment" : @"cube_probe_fragment"];
    p.colorAttachments[0].pixelFormat = format;
    CHECK(p.vertexFunction && p.fragmentFunction);
    auto pipeline = [device newRenderPipelineStateWithDescriptor:p error:&error];
    if (error) std::fprintf(stderr, "%s\n", error.description.UTF8String);
    CHECK(pipeline && !error);
    auto *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:faces height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageRenderTarget;
    auto output = [device newTextureWithDescriptor:d];
    auto *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    CHECK(output && pass);
    pass.colorAttachments[0].texture = output;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto queue = [device newCommandQueue];
    auto command = [queue commandBuffer];
    auto encoder = [command renderCommandEncoderWithDescriptor:pass];
    CHECK(encoder);
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentTexture:cube atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    if (command.error) std::fprintf(stderr, "%s\n", command.error.description.UTF8String);
    CHECK(command.status == MTLCommandBufferStatusCompleted && !command.error);
    std::array<Pixel, faces> readback{};
    [output getBytes:readback.data() bytesPerRow:sizeof(readback)
           fromRegion:MTLRegionMake2D(0, 0, faces, 1) mipmapLevel:0];
    for (NSUInteger face = 0; face < faces; ++face) {
        if (readback[face] != texel(face+(array ? faces : 0), 1, 5)) {
            const auto &p = readback[face];
            std::fprintf(stderr, "face %lu sampled (%u,%u,%u,%u)\n", (unsigned long)face, p[0], p[1], p[2], p[3]);
            CHECK(false);
        }
    }
}

void privatePixels(id<MTLDevice> device,const char *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:path]] error:&error];
    auto pipeline=[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"private_cube_probe"] error:&error];
    CHECK(library && pipeline && !error);
    auto *d=privateDescriptor();
    auto src=[device newTextureWithDescriptor:d];
    auto tail=[src newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2DArray
                                        levels:NSMakeRange(0,1) slices:NSMakeRange(4,2)];
    auto last=[tail newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D
                                           levels:NSMakeRange(0,1) slices:NSMakeRange(1,1)];
    d.usage=MTLTextureUsageShaderWrite;
    auto dst=[device newTextureWithDescriptor:d];
    auto extra=[device newTextureWithDescriptor:d];
    auto outFace=[extra newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D
                                               levels:NSMakeRange(0,1) slices:NSMakeRange(5,1)];
    CHECK(src && tail && last && dst && outFace);
    auto upload=[device newBufferWithLength:faces*8192 options:MTLResourceStorageModeShared];
    auto result=[device newBufferWithLength:(faces+1)*8192 options:MTLResourceStorageModeShared];
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto blit=[cmd blitCommandEncoder];
    CHECK(upload && result && blit);
    const auto zero=MTLOriginMake(0,0,0);
    const auto size=MTLSizeMake(64,64,1);
    for (unsigned face=0;face<faces;++face) {
        auto *p=static_cast<_Float16 *>(upload.contents)+4096*face;
        for (unsigned j=0;j<4096;++j) p[j]=_Float16(face+1);
        p[0]=_Float16(10*(face+1));
        [blit copyFromBuffer:upload sourceOffset:8192*face sourceBytesPerRow:128 sourceBytesPerImage:8192
                  sourceSize:size toTexture:src destinationSlice:face destinationLevel:0 destinationOrigin:zero];
    }
    [blit endEncoding];
    auto enc=[cmd computeCommandEncoder];
    [enc setComputePipelineState:pipeline];
    [enc setTexture:src atIndex:0];
    [enc setTexture:src atIndex:1];
    [enc setTexture:dst atIndex:2];
    [enc setTexture:last atIndex:3];
    [enc setTexture:outFace atIndex:4];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(faces,1,1)];
    [enc endEncoding];
    blit=[cmd blitCommandEncoder];
    for (unsigned face=0;face<faces;++face)
        [blit copyFromTexture:dst sourceSlice:face sourceLevel:0 sourceOrigin:zero sourceSize:size toBuffer:result
            destinationOffset:8192*face destinationBytesPerRow:128 destinationBytesPerImage:8192];
    [blit copyFromTexture:extra sourceSlice:5 sourceLevel:0 sourceOrigin:zero sourceSize:size toBuffer:result
        destinationOffset:8192*faces destinationBytesPerRow:128 destinationBytesPerImage:8192];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
    for (unsigned face=0;face<faces;++face) {
        auto *values=static_cast<const _Float16 *>(result.contents);
        CHECK(values[4096*face]==_Float16(11*(face+1)+60) && values[4096*faces+face]==values[4096*face]);
    }
    std::puts("PASS Apple private R16Float Cube sample + face read + nested read -> six face writes");
}
#else
void layeredBlits(xMetalDevice *device)
{
    auto *d = descriptor();
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = faces;
    auto *array = [device newTextureWithDescriptor:d];
    CHECK(array && array.textureType == MTLTextureType2DArray && array.arrayLength == faces);
    const auto level = NSMakeRange(0, 1);
    auto *tail = [array newTextureViewWithPixelFormat:format textureType:MTLTextureType2DArray
                                              levels:level slices:NSMakeRange(4, 2)];
    auto *last = [tail newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                             levels:level slices:NSMakeRange(1, 1)];
    CHECK(tail && last && last.parentTexture == tail && last.parentRelativeSlice == 1);
    CHECK(![tail newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                       levels:level slices:NSMakeRange(2, 1)]);
    std::array<uint32_t, faces> colors{0xff0000ff, 0xff00ff00, 0xffff0000, 0xffffffff, 0xff000000, 0xff3979aa};
    auto *source = [device newBufferWithBytes:colors.data() length:sizeof(colors) options:0];
    auto *target = [device newBufferWithLength:sizeof(colors) options:0];
    auto *queue = [device newCommandQueue];
    auto *cmd = [queue commandBuffer];
    auto *blit = [cmd blitCommandEncoder];
    const auto origin = MTLOriginMake(1, 3, 0);
    const auto extent = MTLSizeMake(1, 1, 1);
    constexpr auto row = sizeof(colors[0]);
    for (NSUInteger face = 0; face < faces; ++face) {
        [blit copyFromBuffer:source sourceOffset:face * row sourceBytesPerRow:row sourceBytesPerImage:0
                  sourceSize:extent toTexture:array destinationSlice:face destinationLevel:0 destinationOrigin:origin];
    }
    for (NSUInteger face = 0; face < faces; ++face) {
        const bool fromView = face + 1 == faces;
        [blit copyFromTexture:fromView ? last : array sourceSlice:fromView ? 0 : face sourceLevel:0
                 sourceOrigin:origin sourceSize:extent toBuffer:target destinationOffset:face * row
        destinationBytesPerRow:row destinationBytesPerImage:0];
    }
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
    CHECK(!std::memcmp(target.contents, colors.data(), sizeof(colors)));

    cmd = [queue commandBuffer];
    blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:array sourceSlice:faces sourceLevel:0 sourceOrigin:origin sourceSize:extent
                  toBuffer:target destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:0];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error.code == MTLCommandBufferErrorInvalidResource &&
          !cmd.submittedFence && !std::memcmp(target.contents, colors.data(), sizeof(colors)));
    std::puts("PASS: existing 2D array blits isolate six slices and honor a nested last-slice view");
#if defined(XMETAL_FDL)
    const auto region = MTLRegionMake2D(origin.x, origin.y, extent.width, extent.height);
    colors.back() ^= 0x000ff0ff;
    [last replaceRegion:region mipmapLevel:0 withBytes:&colors.back() bytesPerRow:row];
    for (NSUInteger slice = 0; slice < faces; ++slice) {
        uint32_t pixel = 0;
        [array getBytes:&pixel bytesPerRow:row bytesPerImage:0 fromRegion:region mipmapLevel:0 slice:slice];
        CHECK(pixel == colors[slice]);
    }
    std::puts("PASS: CPU writes through the tail view change only its matching array slice");
#endif
}

#if defined(XMETAL_FDL)
void volumeTransfer(xMetalDevice *device)
{
    auto *d = descriptor();
    d.textureType = MTLTextureType3D;
    d.depth = 4;
    auto *texture = [device newTextureWithDescriptor:d];
    CHECK(texture && texture.textureType == MTLTextureType3D && texture.depth == 4 && texture.arrayLength == 1);
    const auto region = MTLRegionMake3D(1, 3, 1, 2, 2, 2);
    constexpr NSUInteger row = 3, plane = 8;
    constexpr uint32_t guard = 0xaa0000ff;
    std::array<uint32_t, 2 * plane> source{}, readback{};
    source.fill(guard);
    readback.fill(guard);
    for (NSUInteger z = 0; z < 2; ++z)
        for (NSUInteger y = 0; y < 2; ++y)
            for (NSUInteger x = 0; x < 2; ++x) source[z * plane + y * row + x] = uint32_t(z * 7 + y * 3 + x);
    [texture replaceRegion:region mipmapLevel:0 slice:0 withBytes:source.data()
               bytesPerRow:row * sizeof(uint32_t) bytesPerImage:plane * sizeof(uint32_t)];
    [texture getBytes:readback.data() bytesPerRow:row * sizeof(uint32_t) bytesPerImage:plane * sizeof(uint32_t)
           fromRegion:region mipmapLevel:0 slice:0];
    CHECK(readback == source);
    const auto *pixels = static_cast<const uint32_t *>(texture.backing->contents());
    const auto pitch = texture.bytesPerRow / sizeof(uint32_t);
    constexpr NSUInteger layer = 4096 / sizeof(uint32_t);
    CHECK(pixels && texture.backing->length() == 4 * 4096);
    for (NSUInteger z = 0; z < 2; ++z)
        for (NSUInteger y = 0; y < 2; ++y)
            for (NSUInteger x = 0; x < 2; ++x)
                CHECK(pixels[(z + 1) * layer + (y + 3) * pitch + x + 1] == source[z * plane + y * row + x]);
    bool rejected = false;
    @try {
        [texture replaceRegion:MTLRegionMake3D(1, 3, 3, 2, 2, 2) mipmapLevel:0 slice:0 withBytes:source.data()
                   bytesPerRow:row * sizeof(uint32_t) bytesPerImage:plane * sizeof(uint32_t)];
    } @catch (NSException *exception) {
        rejected = [exception.name isEqual:NSInvalidArgumentException];
    }
    CHECK(rejected);
    std::puts("PASS: CPU volume transfers honor origin.z, row/plane padding and depth bounds");
}
#endif

#if defined(XMETAL_FDL)
void cubePackets(HostChannel &host, uint64_t va, unsigned words, uint64_t base,
                 unsigned type, unsigned cubes, unsigned &seen, bool r16, bool nested=false)
{
    auto *data=reinterpret_cast<const uint32_t *>(host.translate(va,words*4,1));
    const unsigned start = (!nested && words >= sm8850gpu::context::prefixWords &&
        !std::memcmp(data, sm8850gpu::context::prefix.data(), sm8850gpu::context::commonWords * 4))
        ? unsigned(sm8850gpu::context::prefixWords) : 0u;
    for (unsigned i=start;i<words;) {
        const auto header=data[i++], packet=header>>28, n=header&(packet==4 ? 127 : 16383);
        CHECK((packet==4 || packet==7) && n<=words-i);
        if (packet==7 && ((header>>16)&127)==0x3f) {
            CHECK(!nested && n==3);
            cubePackets(host,data[i]|(uint64_t(data[i+1])<<32),data[i+2],base,type,cubes,seen,r16,true);
        } else if (packet==4 && ((header>>8)&0x3ffff)==0xa9e4) {
            CHECK(n==2);
            const auto addr=data[i]|(uint64_t(data[i+1])<<32);
            const auto *d=reinterpret_cast<const uint32_t *>(host.translate(addr,80,1));
            CHECK((d[0]|(uint64_t(d[1]&0x1ffff)<<32))==base);
            const unsigned width=r16 ? 64 : side;
            CHECK(((d[1]>>17)&7)==type && (d[1]>>20)==cubes && d[2]==(width|(width<<15)));
            CHECK((d[3]&255)==(r16 ? 0x17u : 0x30u) && (d[6]&0xffffff)==(r16 ? 128u : 64u)*8 &&
                  (d[7]&0x7fffff)==(r16 ? 2u : 1u));
            CHECK(d[16] && !(d[17]&(3u<<30)) && !d[19]);
            ++seen;
        }
        i+=n;
    }
}

void privateBlits(xMetalDevice *device,xMetalTexture *cube,xMetalTexture *last,TimelineChannel &trace)
{
    auto *d=privateDescriptor();
    auto *same=[cube newTextureViewWithPixelFormat:d.pixelFormat];
    CHECK(same && same.backing==cube.backing && same.usage==MTLTextureUsageShaderRead);
    CHECK(![cube newTextureViewWithPixelFormat:MTLPixelFormatR16Unorm]);
    CHECK(![cube newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D
                                       levels:NSMakeRange(0,1) slices:NSMakeRange(6,1)]);
    CHECK(![last newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D
                                       levels:NSMakeRange(0,1) slices:NSMakeRange(1,1)]);
    auto hd=[MTLHeapDescriptor new];
    hd.storageMode=MTLStorageModePrivate;
    auto plan=[device heapTextureSizeAndAlignWithDescriptor:d];
    CHECK(plan.size>=49152 && plan.align);
    hd.size=2*plan.size;
    auto *automatic=[device newHeapWithDescriptor:hd];
    auto *a=[automatic newTextureWithDescriptor:d];
    hd.type=MTLHeapTypePlacement;
    auto *placement=[device newHeapWithDescriptor:hd];
    auto *b=[placement newTextureWithDescriptor:d offset:plan.size];
    CHECK(a && b && !a.backing->contents() && !b.backing->contents() && b.heapOffset==plan.size);
    auto *alias=[placement newTextureWithDescriptor:d offset:plan.size];
    CHECK(alias && alias.backing==b.backing && alias.backing->privateLinearCube());
    auto *flat=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:d.pixelFormat width:128 height:192 mipmapped:NO];
    flat.storageMode=MTLStorageModePrivate;
    flat.usage=MTLTextureUsageShaderRead;
    flat.allowGPUOptimizedContents=NO;
    NSUInteger bytes=0,pitch=0;
    CHECK([device measureTexture:flat length:&bytes bytesPerRow:&pitch] && bytes==b.backing->length());
    CHECK(![placement newTextureWithDescriptor:flat offset:plan.size] && b.backing->privateLinearCube());
    auto *tiled=[placement newTextureWithDescriptor:flat offset:0];
    CHECK(tiled && tiled.backing->privateImageLayout() && ![placement newTextureWithDescriptor:d offset:0]);
    d.storageMode=MTLStorageModeShared;
    auto *shared=[device newTextureWithDescriptor:d];
    CHECK(shared);
    constexpr NSUInteger plane=8192;
    std::array<uint16_t,faces*plane/2> data{};
    for (unsigned i=0;i<data.size();++i) data[i]=uint16_t(i+1);
    auto *src=[device newBufferWithBytes:data.data() length:sizeof(data) options:0];
    auto *dst=[device newBufferWithLength:sizeof(data) options:0];
    auto *q=[device newCommandQueue];
    auto *cmd=[q commandBuffer];
    auto *blit=[cmd blitCommandEncoder];
    const auto zero=MTLOriginMake(0,0,0);
    const auto extent=MTLSizeMake(64,64,1);
    for (unsigned i=0;i<faces;++i)
        [blit copyFromBuffer:src sourceOffset:i*plane sourceBytesPerRow:128 sourceBytesPerImage:plane
                  sourceSize:extent toTexture:a destinationSlice:i destinationLevel:0 destinationOrigin:zero];
    [blit copyFromTexture:a toTexture:b];
    [blit copyFromTexture:b toTexture:shared];
    [blit copyFromTexture:shared toTexture:same];
    for (unsigned i=0;i<faces;++i)
        [blit copyFromTexture:i==5 ? last : cube sourceSlice:i==5 ? 0 : i sourceLevel:0 sourceOrigin:zero
                   sourceSize:extent toBuffer:dst destinationOffset:i*plane destinationBytesPerRow:128 destinationBytesPerImage:plane];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence && !std::memcmp(dst.contents,data.data(),sizeof(data)));
    const uint64_t end=cube.backing->gpuAddress()+sizeof(data)-2;
    const auto tileVA=tiled.backing->gpuAddress(), facesVA=a.backing->gpuAddress();
    const uint64_t expectedSrc[]={src.backing->gpuAddress()+2,end,facesVA+8190,
                                  cube.backing->gpuAddress()+5*plane,tileVA,tileVA};
    const uint64_t expectedDst[]={end,facesVA+8190,dst.backing->gpuAddress()+2,
                                  tileVA,facesVA+4*plane,facesVA+5*plane};
    unsigned copies=0;
    auto inspectCopies=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
        auto *p=reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
        std::map<unsigned,uint32_t> regs;
        for (unsigned i=0;i<ib.bytes/4;) {
            unsigned header=p[i++],kind=header>>28,n=header&(kind==4 ? 127 : 16383);
            CHECK((kind==4 || kind==7) && n<=ib.bytes/4-i);
            if (kind==4) {
                for (unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x2c) {
                CHECK(copies<6);
                if (copies<3) CHECK(regs.at(0x8505)==regs.at(0x8506));
                else CHECK(regs.at(0x8505)==0 && regs.at(0x8506)==(63u|(63u<<16)));
                CHECK((regs.at(0xb2c2)|(uint64_t(regs.at(0xb2c3))<<32))==expectedSrc[copies]);
                CHECK((regs.at(0x8c18)|(uint64_t(regs.at(0x8c19))<<32))+2*regs.at(0x8505)==expectedDst[copies]);
                ++copies;
            }
            i+=n;
        }
    };
    trace.inspect=inspectCopies;
    cmd=[q commandBuffer];
    blit=[cmd blitCommandEncoder];
    const auto corner=MTLOriginMake(63,63,0);
    const auto one=MTLSizeMake(1,1,1);
    [blit copyFromBuffer:src sourceOffset:2 sourceBytesPerRow:2 sourceBytesPerImage:2 sourceSize:one
               toTexture:last destinationSlice:0 destinationLevel:0 destinationOrigin:corner];
    [blit copyFromTexture:cube sourceSlice:5 sourceLevel:0 sourceOrigin:corner sourceSize:one
                toTexture:a destinationSlice:0 destinationLevel:0 destinationOrigin:corner];
    [blit copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:corner sourceSize:one
                 toBuffer:dst destinationOffset:2 destinationBytesPerRow:2 destinationBytesPerImage:2];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.error) NSLog(@"%@",cmd.error);
    CHECK(!cmd.error && cmd.submittedFence && copies==3);
    trace.inspect={};
    cmd=[q commandBuffer];
    blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:cube sourceSlice:4 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                toTexture:last destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    [blit copyFromTexture:last sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                 toBuffer:dst destinationOffset:0 destinationBytesPerRow:128 destinationBytesPerImage:plane];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence && !std::memcmp(dst.contents,data.data()+4*plane/2,plane));
    trace.inspect=inspectCopies;
    cmd=[q commandBuffer];
    blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:last sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                toTexture:tiled destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    for (NSUInteger face:{4u,5u})
        [blit copyFromTexture:tiled sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                    toTexture:a destinationSlice:face destinationLevel:0 destinationOrigin:zero];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence && copies==6);
    trace.inspect={};
    std::puts("PASS private R16Float tiled 2D <-> Cube faces 4/5, adjacent faces and heap layout isolation");
    for (bool write:{false,true}) {
        bool rejected=false;
        @try {
            if (write) [last replaceRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0 withBytes:data.data() bytesPerRow:128];
            else [last getBytes:data.data() bytesPerRow:128 fromRegion:MTLRegionMake2D(0,0,64,64) mipmapLevel:0];
        } @catch (NSException *e) { rejected=[e.name isEqual:NSInvalidArgumentException]; }
        CHECK(rejected);
    }
    const auto before=trace.snapshot().submissions;
    cmd=[q commandBuffer];
    blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:cube sourceSlice:6 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                 toBuffer:dst destinationOffset:0 destinationBytesPerRow:128 destinationBytesPerImage:plane];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.error && !cmd.submittedFence && trace.snapshot().submissions==before);
    cmd=[q commandBuffer];
    blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:cube sourceSlice:5 sourceLevel:0 sourceOrigin:zero sourceSize:extent
                toTexture:last destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.error && !cmd.submittedFence && trace.snapshot().submissions==before);
    std::puts("PASS private R16Float six faces, automatic/placement heaps, GPU copies, nested face 5, CPU and slice rejection");
}

void privateCompute(xMetalDevice *device,xMetalLibrary *lib,xMetalTexture *cube,xMetalTexture *last,TimelineChannel &trace)
{
    NSError *error=nil;
    auto *fn=[lib newFunctionWithName:@"private_cube_probe"];
    auto *pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(fn && pipeline && !error);
    auto *d=privateDescriptor();
    d.usage=MTLTextureUsageShaderWrite;
    auto *dst=[device newTextureWithDescriptor:d];
    auto *q=[device newCommandQueue];
    d.usage|=MTLTextureUsageShaderRead;
    auto *extra=[device newTextureWithDescriptor:d];
    auto *tail=[extra newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2DArray
                                             levels:NSMakeRange(0,1) slices:NSMakeRange(4,2)];
    auto *outFace=[tail newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D
                                               levels:NSMakeRange(0,1) slices:NSMakeRange(1,1)];
    CHECK(dst && q && dst.backing!=cube.backing && outFace && outFace.usage==d.usage);
    unsigned launches=0;
    trace.inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
        std::map<unsigned,uint32_t> regs;
        auto *p=reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
        for (unsigned i=0;i<ib.bytes/4;) {
            unsigned header=p[i++],kind=header>>28,n=header&(kind==4 ? 127 : 16383);
            CHECK((kind==4 || kind==7) && n<=ib.bytes/4-i);
            if (kind==4) {
                for (unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==1 && p[i+2]==1 && p[i+3]==1);
                auto table=[&](unsigned reg,unsigned count) {
                    uint64_t va=regs.at(reg)|(uint64_t(regs.at(reg+1))<<32);
                    auto *t=reinterpret_cast<const uint32_t *>(h.translate(va,64*regs.at(count),1));
                    return t;
                };
                auto check=[](const uint32_t *t,uint64_t va,unsigned type,unsigned layers) {
                    CHECK((t[0]|(uint64_t(t[1]&0x1ffff)<<32))==va);
                    CHECK(((t[1]>>17)&7)==type && (t[1]>>20)==layers && t[2]==(64|(64<<15)));
                    CHECK((t[3]&255)==0x17 && (t[6]&0xffffff)==128*8 && (t[7]&0x7fffff)==2);
                };
                CHECK(regs.at(0xa9ba)==3 && regs.at(0xaa00)==2);
                auto *sampled=table(0xa9e6,0xa9ba);
                auto base=cube.backing->gpuAddress();
                check(sampled,base,2,1);
                check(sampled+16,base,1,6);
                check(sampled+32,base+5*8192,1,1);
                auto *storage=table(0xa9f8,0xaa00);
                check(storage,dst.backing->gpuAddress(),1,6);
                check(storage+16,extra.backing->gpuAddress()+5*8192,1,1);
                ++launches;
            }
            i+=n;
        }
    };
    auto *readOnly=[device newTextureWithDescriptor:privateDescriptor()];
    CHECK(readOnly);
    for (unsigned mode=0;mode<5;++mode) {
        const auto before=trace.snapshot().submissions;
        auto *cmd=[q commandBuffer];
        auto *enc=[cmd computeCommandEncoder];
        [enc setComputePipelineState:pipeline];
        [enc setTexture:mode==1 ? last : mode==2 ? dst : cube atIndex:0];
        [enc setTexture:cube atIndex:1];
        [enc setTexture:mode==3 ? readOnly : dst atIndex:2];
        [enc setTexture:last atIndex:3];
        [enc setTexture:mode==4 ? last : outFace atIndex:4];
        [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(faces,1,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (mode==0) {
            if (cmd.error) NSLog(@"%@",cmd.error);
            CHECK(!cmd.error && cmd.submittedFence && launches==1 && trace.snapshot().submissions==before+1);
        } else CHECK(cmd.error && !cmd.submittedFence && trace.snapshot().submissions==before);
    }
    trace.inspect={};
    std::puts("PASS private R16Float Cube sample, face read/write, nested 2D read and usage rejection");
}

int nativeCubes(const char *path)
{
    auto channel=std::make_unique<TimelineChannel>();
    auto *trace=channel.get();
    trace->host.device.va_size=32u<<20;
    trace->host.allowPrivateBuffers=true;
    trace->allow(40);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto *device=[[xMetalDevice alloc] initWithSession:std::move(session)];
    CHECK(device);
    constexpr auto level=NSRange{0,1};
    auto *d=descriptor();
    NSUInteger size=0, row=0;
    CHECK([device measureTexture:d length:&size bytesPerRow:&row] && size==faces*4096 && row==64);
    auto *cube=[device newTextureWithDescriptor:d];
    CHECK(cube && cube.textureType==MTLTextureTypeCube && cube.arrayLength==1 && cube.depth==1);
    auto *same=[cube newTextureViewWithPixelFormat:format];
    CHECK(same && same.parentTexture==cube && same.arrayLength==1 && same.backing==cube.backing);
    const auto allocationCount=trace->snapshot().allocations;
    for (unsigned i=0;i<7;++i) {
        MTLTextureDescriptor *bad=[d copy];
        if (i==0) bad.width=0;
        if (i==1) bad.height=side*2;
        if (i==2) bad.arrayLength=2;
        if (i==3) bad.sampleCount=4;
        if (i==4) bad.mipmapLevelCount=2;
        if (i==5) bad.usage|=MTLTextureUsageRenderTarget;
        if (i==6) bad.storageMode=MTLStorageModePrivate;
        CHECK(![device measureTexture:bad length:&size bytesPerRow:&row] && ![device newTextureWithDescriptor:bad]);
    }
    CHECK(trace->snapshot().allocations==allocationCount);
    d.textureType=MTLTextureTypeCubeArray;
    d.arrayLength=2;
    auto *array=[device newTextureWithDescriptor:d];
    CHECK(array && array.arrayLength==2 && array.backing->length()==2*faces*4096);
    auto *second=[array newTextureViewWithPixelFormat:format textureType:MTLTextureTypeCube
                                              levels:level slices:NSMakeRange(faces,faces)];
    auto *face=[second newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                              levels:level slices:NSMakeRange(5,1)];
    CHECK(second && second.parentTexture==array && second.arrayLength==1 && second.parentRelativeSlice==faces);
    CHECK(face && face.parentTexture==second && face.parentRelativeSlice==5 && face.backing==array.backing);
    CHECK(![array newTextureViewWithPixelFormat:format textureType:MTLTextureTypeCube
                                        levels:level slices:NSMakeRange(1,faces)]);
    CHECK(![second newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                         levels:level slices:NSMakeRange(faces,1)]);
    const auto region=MTLRegionMake2D(1,5,1,1);
    for (NSUInteger i=0;i<2*faces;++i) {
        const uint32_t color=0xff000001u+uint32_t(i)*0x010309u;
        [array replaceRegion:region mipmapLevel:0 slice:i withBytes:&color bytesPerRow:4 bytesPerImage:4];
        if (i<faces) [same replaceRegion:region mipmapLevel:0 slice:i withBytes:&color bytesPerRow:4 bytesPerImage:4];
    }
    auto *queue=[device newCommandQueue];
    auto *cmd=[queue commandBuffer];
    auto *blit=[cmd blitCommandEncoder];
    [blit copyFromTexture:cube toTexture:second];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error && cmd.submittedFence);
    for (NSUInteger i=0;i<2*faces;++i) {
        uint32_t color=0;
        [array getBytes:&color bytesPerRow:4 bytesPerImage:4 fromRegion:region mipmapLevel:0 slice:i];
        CHECK(color==0xff000001u+uint32_t(i%faces)*0x010309u);
    }
    uint32_t last=0;
    [face getBytes:&last bytesPerRow:4 fromRegion:region mipmapLevel:0];
    CHECK(last==0xff000001u+5*0x010309u);
    auto *color=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:6 height:1 mipmapped:NO];
    color.usage=MTLTextureUsageRenderTarget;
    color.storageMode=MTLStorageModeShared;
    auto *pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=[device newTextureWithDescriptor:color];
    pass.loadAction=MTLLoadActionClear;
    pass.storeAction=MTLStoreActionStore;
    NSError *error=nil;
    auto *lib=[device newLibraryWithFile:[NSString stringWithUTF8String:path] error:&error];
    CHECK(lib && !error && pass.colorTexture);
    auto *halfDesc=privateDescriptor();
    CHECK([device measureTexture:halfDesc length:&size bytesPerRow:&row] && size==49152 && row==128);
    const auto beforeBad=trace->snapshot().allocations;
    for (unsigned i=0;i<10;++i) {
        MTLTextureDescriptor *bad=[halfDesc copy];
        if (i==0) bad.width=63;
        if (i==1) bad.depth=2;
        if (i==2) bad.arrayLength=2;
        if (i==3) bad.sampleCount=4;
        if (i==4) bad.mipmapLevelCount=2;
        if (i==5) bad.usage|=MTLTextureUsageRenderTarget;
        if (i==6) bad.textureType=MTLTextureTypeCubeArray;
        if (i==7) bad.usage=MTLTextureUsageUnknown;
        if (i==8) bad.width=bad.height=16385;
        if (i==9) bad.pixelFormat=MTLPixelFormatRG16Float;
        NSUInteger length=0,pitch=0;
        CHECK(![device measureTexture:bad length:&length bytesPerRow:&pitch] && ![device newTextureWithDescriptor:bad]);
    }
    CHECK(trace->snapshot().allocations==beforeBad);
    auto *halfCube=[device newTextureWithDescriptor:halfDesc];
    CHECK(halfCube && halfCube.storageMode==MTLStorageModePrivate && !halfCube.buffer &&
          !halfCube.backing->contents() && halfCube.backing->length()==size);
    const uint64_t av=array.backing->gpuAddress();
    auto *halfTail=[halfCube newTextureViewWithPixelFormat:MTLPixelFormatR16Float textureType:MTLTextureType2DArray
                                                   levels:level slices:NSMakeRange(4,2)];
    auto *halfFace=[halfTail newTextureViewWithPixelFormat:MTLPixelFormatR16Float textureType:MTLTextureType2D
                                                   levels:level slices:NSMakeRange(1,1)];
    CHECK(halfFace && halfFace.parentTexture==halfTail && halfFace.parentRelativeSlice==1 &&
          halfFace.backing==halfCube.backing && halfFace.storageMode==MTLStorageModePrivate);
    privateBlits(device,halfCube,halfFace,*trace);
    privateCompute(device,lib,halfCube,halfFace,*trace);
    for (unsigned i=0;i<7;++i) {
        const bool mismatch=i==4;
        NSString *name=i==1 ? @"cube_array_probe_fragment" : (i==3 || i==6) ? @"cube_face_probe_fragment" : @"cube_probe_fragment";
        auto *pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=format;
        auto *p=[device newRenderPipelineStateWithDescriptor:pd vertexFunction:[lib newFunctionWithName:@"cube_probe_vertex"]
                      fragmentFunction:[lib newFunctionWithName:name] error:&error];
        if (!p) NSLog(@"%@ %@",name,error);
        CHECK(p && !error);
        xMetalTexture *source=i==0 ? same : (i==1 || mismatch) ? array : i==2 ? second : face;
        if (i>=5) source=i==5 ? halfCube : halfFace;
        const uint64_t base=i>=5 ? halfCube.backing->gpuAddress()+(i==6 ? 5*8192 : 0) :
            i==0 ? cube.backing->gpuAddress() : av+(i==2 ? faces*4096 : i==3 ? 11*4096 : 0);
        unsigned seen=0;
        trace->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
            cubePackets(h,ib.iova,ib.bytes/4,base,(i==3 || i==6) ? 1 : 2,i==1 ? 2 : 1,seen,i>=5);
        };
        cmd=[queue commandBuffer];
        auto *encoder=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(encoder);
        [encoder setRenderPipelineState:p];
        [encoder setFragmentTexture:source atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        const auto before=trace->snapshot().submissions;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (mismatch) CHECK(cmd.error && !cmd.submittedFence && !seen && trace->snapshot().submissions==before);
        else {
            if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
            CHECK(!cmd.error && cmd.submittedFence && seen && trace->snapshot().submissions==before+1);
        }
        trace->inspect={};
    }
    std::puts("PASS Cube/CubeArray face uploads, six-face blit, native sampler packets, subview offsets, wrong-type rejection");
    layeredBlits(device);
    volumeTransfer(device);
    return 0;
}
#else
int xmetalProbe(bool guard)
{
    static Events events;
    auto channel = std::make_unique<HostChannel>(events);
    channel->params.max_bo_bytes = 2u << 20;
    channel->device.va_size = 8u << 20;
    std::shared_ptr<Session> session;
    CHECK(Session::open(std::move(channel), session) == kIOReturnSuccess);
    auto *device = [[xMetalDevice alloc] initWithSession:std::move(session)];
    CHECK(device);
    MTLTextureDescriptor *control = [descriptor() copy];
    control.textureType = MTLTextureType2D;
    CHECK([device newTextureWithDescriptor:control]);
    const auto allocations = events.allocations;
    auto *d = descriptor();
    NSUInteger size = 0, row = 0;
    const bool measured = [device measureTexture:d length:&size bytesPerRow:&row];
    auto *cube = [device newTextureWithDescriptor:d];
    if (!guard && !cube) {
        std::fputs("REPRO: xMetal returns nil for Shared ShaderRead RGBA8Unorm 8x8 Cube (boot152 VectorKit descriptor)\n", stderr);
        return 1;
    }
    if (!guard) {
        CHECK(measured && size && row && cube.textureType == MTLTextureTypeCube && cube.arrayLength == 1);
        std::puts("Cube allocated; this host-only check does not run native Cube sampling");
        return 0;
    }
    CHECK(!measured && !cube && events.allocations == allocations && !events.submissions);
    for (unsigned i = 0; i < 6; ++i) {
        MTLTextureDescriptor *bad = [d copy];
        if (i == 0) bad.width = 0;
        if (i == 1) bad.height = side * 2;
        if (i == 2) bad.arrayLength = 2;
        if (i == 3) bad.depth = 2;
        if (i == 4) bad.sampleCount = 4;
        if (i == 5) { bad.textureType = MTLTextureTypeCubeArray; bad.arrayLength = 2; }
        CHECK(![device measureTexture:bad length:&size bytesPerRow:&row] && ![device newTextureWithDescriptor:bad]);
    }
    CHECK(events.allocations == allocations && !events.submissions);
    std::puts("PASS: unsupported Cube and malformed descriptors fail closed; no Cube BO allocation or submission");
    layeredBlits(device);
    return 0;
}
#endif
#endif
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
#if defined(XMETAL_APPLE_REFERENCE)
        if (argc != 2) return 2;
        auto device = MTLCreateSystemDefaultDevice();
        CHECK(device);
        privatePixels(device,argv[1]);
        sampleFaces(device, uploadFaces(device), argv[1]);
        sampleFaces(device, uploadFaces(device,true), argv[1]);
        std::puts("PASS: Cube and second CubeArray layer produce six asymmetric reference pixels each");
#elif defined(XMETAL_FDL)
        if (argc!=2) return 2;
        return nativeCubes(argv[1]);
#else
        const bool guard = argc == 2 && !std::strcmp(argv[1], "--guard");
        if (argc != 1 && !guard) return 2;
        return xmetalProbe(guard);
#endif
    }
}
