// SPDX-License-Identifier: BSD-2-Clause-Patent
// Apple GPU oracle for the same sparse_read kernels used by the PM4 test.
// The reference uses a sparse heap so it also runs before placement sparse.
#import <Metal/Metal.h>
#include "SparseTableCases.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)

static void integerRead(id<MTLDevice> device,id<MTLLibrary> library,NSString *name,
                        MTLPixelFormat format,MTLTextureType type)
{
    const auto shape=[device sparseTileSizeWithTextureType:type pixelFormat:format sampleCount:1];
    const NSUInteger width=2*shape.width,cpp=format==MTLPixelFormatRG16Uint ? 4u : 8u;
    const auto pitch=cpp*shape.width;
    CHECK(width && shape.height && shape.depth && pitch*shape.height*shape.depth==device.sparseTileSizeInBytes);
    auto hd=[MTLHeapDescriptor new];
    hd.type=MTLHeapTypeSparse;
    hd.storageMode=MTLStorageModePrivate;
    hd.hazardTrackingMode=MTLHazardTrackingModeTracked;
    hd.size=device.sparseTileSizeInBytes*4;
    auto heap=[device newHeapWithDescriptor:hd];
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:2*shape.height mipmapped:NO];
    d.storageMode=MTLStorageModePrivate;
    d.usage=MTLTextureUsageShaderRead;
    d.textureType=type;
    const NSUInteger slice=type==MTLTextureType2DArray ? 1 : 0,z=type==MTLTextureType3D ? 2 : 0;
    d.arrayLength=slice+1;
    d.depth=z ? 3*shape.depth : 1;
    auto texture=[heap newTextureWithDescriptor:d];
    auto upload=[device newBufferWithLength:pitch options:MTLResourceStorageModeShared];
    auto out=[device newBufferWithLength:16*(width+1) options:MTLResourceStorageModeShared];
    auto queue=[device newCommandQueue];
    NSError *error=nil;
    auto pso=[device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
    CHECK(texture && texture.isSparse && upload && out && queue && pso && !error);
    for (NSUInteger tile=0;tile<2;++tile) {
        auto cmd=[queue commandBuffer];
        auto map=[cmd resourceStateCommandEncoder];
        if (tile) [map updateTextureMapping:texture mode:MTLSparseTextureMappingModeUnmap
            region:MTLRegionMake3D(0,0,z/shape.depth,1,1,1) mipLevel:0 slice:slice];
        [map updateTextureMapping:texture mode:MTLSparseTextureMappingModeMap
            region:MTLRegionMake3D(tile,0,z/shape.depth,1,1,1) mipLevel:0 slice:slice];
        [map endEncoding];
        // Include a resident zero and channels with their high bit set.
        for (NSUInteger i=0;i<shape.width;++i) {
            uint32_t a=i ? (cpp==4 ? 0xc000u : 0xc0000000u)+i : 0;
            if (cpp==4) static_cast<uint32_t *>(upload.contents)[i]=a|(a<<16);
            else static_cast<uint64_t *>(upload.contents)[i]=a|(uint64_t(a)<<32);
        }
        std::memset(out.contents,0xd5,out.length);
        auto copy=[cmd blitCommandEncoder];
        [copy copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch
            sourceSize:MTLSizeMake(shape.width,1,1) toTexture:texture destinationSlice:slice
            destinationLevel:0 destinationOrigin:MTLOriginMake(tile*shape.width,0,z)];
        [copy endEncoding];
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pso];
        [e setTexture:texture atIndex:3];
        [e setBuffer:out offset:0 atIndex:1];
        [e dispatchThreads:MTLSizeMake(width,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted);
        auto p=static_cast<uint32_t *>(out.contents);
        for (NSUInteger i=0;i<=width;++i,p+=4) {
            if (i==width || i/shape.width!=tile) {
                const uint32_t fill=i==width ? 0xd5d5d5d5u : ~0u;
                CHECK(p[0]==fill && p[1]==fill && p[2]==fill && p[3]==fill);
            } else {
                uint32_t a=i%shape.width ? (cpp==4 ? 0xc000u : 0xc0000000u)+i%shape.width : 0;
                CHECK(p[0]==a && p[1]==a && !p[2] && p[3]==1);
            }
        }
    }
    std::printf("PASS Apple GPU %s %lu texels, swapped resident page, zero, high bits and guards\n",
                name.UTF8String,(unsigned long)width*2);
}

static void argumentTables(id<MTLDevice> device,id<MTLLibrary> library)
{
    // Populate one full tile. Move it to the opposite edge between
    // passes. Include an unbacked texture and a fully-backed zero.
    auto format=MTLPixelFormatRGBA8Unorm;
    auto tile=[device sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:format sampleCount:1];
    const auto width=tile.width*2,height=tile.height*2,pitch=tile.width*4;
    CHECK(width && height && tile.depth==1 && tile.height*pitch==device.sparseTileSizeInBytes);
    auto hd=[MTLHeapDescriptor new];
    hd.type=MTLHeapTypeSparse;
    hd.storageMode=MTLStorageModePrivate;
    hd.hazardTrackingMode=MTLHazardTrackingModeTracked;
    hd.size=4*device.sparseTileSizeInBytes;
    auto heap=[device newHeapWithDescriptor:hd];
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    d.storageMode=MTLStorageModePrivate;
    d.usage=MTLTextureUsageShaderRead;
    auto source=[heap newTextureWithDescriptor:d];
    auto empty=[heap newTextureWithDescriptor:d];
    d.storageMode=MTLStorageModeShared;
    auto dense=[device newTextureWithDescriptor:d];
    auto zero=[device newBufferWithLength:4*width*height options:MTLResourceStorageModeShared];
    CHECK(source.isSparse && empty.isSparse && dense && !dense.isSparse && zero.contents);
    std::memset(zero.contents,0,zero.length);
    [dense replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:zero.contents bytesPerRow:4*width];
    auto upload=[device newBufferWithLength:tile.height*pitch options:MTLResourceStorageModeShared];
    auto table=[device newBufferWithLength:524288*sizeof(MTLResourceID) options:MTLResourceStorageModeShared];
    auto result=[device newBufferWithLength:524289*16 options:MTLResourceStorageModeShared];
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto nearest=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    auto sampler=[device newSamplerStateWithDescriptor:sd];
    auto queue=[device newCommandQueue];
    CHECK(upload && table && result && nearest && sampler && queue);
    std::memset(upload.contents,255,upload.length);
    for (unsigned pass=0;pass<2;++pass) {
        auto cmd=[queue commandBuffer];
        auto mapping=[cmd resourceStateCommandEncoder];
        if (pass) [mapping updateTextureMapping:source mode:MTLSparseTextureMappingModeUnmap
                      region:MTLRegionMake2D(0,0,1,1) mipLevel:0 slice:0];
        [mapping updateTextureMapping:source mode:MTLSparseTextureMappingModeMap
                      region:MTLRegionMake2D(pass,0,1,1) mipLevel:0 slice:0];
        [mapping endEncoding];
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:upload.length
              sourceSize:tile toTexture:source destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(pass*tile.width,0,0)];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted);
        for (const auto &item:sparseCases) {
            const unsigned count=item.count,mode=item.samplers;
            NSString *name=@(item.name);
            NSError *error=nil;
            auto pso=[device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
            CHECK(pso && !error);
            std::memset(result.contents,0xa3,result.length);
            std::memset(table.contents,0,table.length);
            cmd=[queue commandBuffer];
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:pso];
            [e setBuffer:table offset:0 atIndex:0];
            [e setBuffer:result offset:0 atIndex:1];
            [e useResource:source usage:MTLResourceUsageRead];
            [e useResource:empty usage:MTLResourceUsageRead];
            [e useResource:dense usage:MTLResourceUsageRead];
            if (item.direct) [e setTexture:dense atIndex:127];
            if (mode==1) [e setSamplerState:sampler atIndex:1];
            [e dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            [e endEncoding];
            auto ids=static_cast<MTLResourceID *>(table.contents);
            for (unsigned i=0;i<count-unsigned(item.direct);++i) ids[i]=(i%3==2 ? dense : i%3 ? empty : source).gpuResourceID;
            if (mode==2) { ids[count]=nearest.gpuResourceID; ids[count+1]=sampler.gpuResourceID; }
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            auto values=static_cast<float *>(result.contents);
            for (unsigned i=0;i<count;++i) {
                const unsigned owner=(i+(item.direct ? 2 : 0))%3;
                const float expected=owner==2 ? 0.0f : !owner && !pass ? 1.0f : item.colorOnly ? 0.0f : -1.0f;
                for (unsigned k=0;k<4;++k) CHECK(values[4*i+k]==expected);
            }
            auto guard=static_cast<uint32_t *>(result.contents);
            for (unsigned i=4*count;i<result.length/4;++i) CHECK(guard[i]==0xa3a3a3a3u);
            std::printf("PASS Apple GPU %s pass %u, %u float4 values and guards\n",name.UTF8String,pass,count);
        }
    }
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==3);
        auto d=MTLCreateSystemDefaultDevice();
        NSError *error=nil;
        auto l=[d newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
        CHECK(d && l && !error);
        integerRead(d,l,@"sparseUint",MTLPixelFormatRG32Uint,MTLTextureType2D);
        integerRead(d,l,@"sparseUshort",MTLPixelFormatRG16Uint,MTLTextureType2D);
        integerRead(d,l,@"sparseUintArray",MTLPixelFormatRG16Uint,MTLTextureType2DArray);
        integerRead(d,l,@"sparseUintVolume",MTLPixelFormatRG32Uint,MTLTextureType3D);
        auto tables=[d newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&error];
        CHECK(tables && !error);
        argumentTables(d,tables);
    }
}
