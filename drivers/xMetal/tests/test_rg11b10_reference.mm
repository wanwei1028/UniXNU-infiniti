// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"line %d: %s\n",__LINE__,#x); std::abort(); } } while(0)
int main(int argc,const char **argv) { @autoreleasepool {
    CHECK(argc==2);
    auto d=MTLCreateSystemDefaultDevice();CHECK(d);
    NSError *error=nil;auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
    if (!lib) std::fprintf(stderr,"%s\n",error.description.UTF8String);CHECK(lib);
    auto pd=[MTLRenderPipelineDescriptor new];pd.vertexFunction=[lib newFunctionWithName:@"vertexMain"];
    pd.fragmentFunction=[lib newFunctionWithName:@"fragmentMain"];pd.colorAttachments[0].pixelFormat=MTLPixelFormatRG11B10Float;
    auto pso=[d newRenderPipelineStateWithDescriptor:pd error:&error];CHECK(pso);
    auto cp=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sampleMain"] error:&error];CHECK(cp);
    auto queue=[d newCommandQueue];CHECK(queue);
    unsigned cases=0;
    for(auto mode:{MTLStorageModeShared,MTLStorageModePrivate})
    for(bool optimized:{false,true})
    for(bool draw:{false,true}) @autoreleasepool {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:82 height:70 mipmapped:NO];
        td.storageMode=mode;CHECK(((td.resourceOptions>>4)&15)==mode);td.resourceOptions=mode==MTLStorageModePrivate?MTLResourceStorageModePrivate:MTLResourceStorageModeShared;CHECK(td.storageMode==mode);td.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;td.allowGPUOptimizedContents=optimized;
        auto t=[d newTextureWithDescriptor:td];CHECK(t && t.pixelFormat==92);
        constexpr NSUInteger pitch=512,rows=70;
        auto read=[d newBufferWithLength:pitch*rows+256 options:MTLResourceStorageModeShared];
        auto sample=[d newBufferWithLength:16 options:MTLResourceStorageModeShared];CHECK(read&&sample);
        std::memset(read.contents,0xa5,read.length);std::memset(sample.contents,0xcd,16);
        auto cb=[queue commandBuffer];auto rp=[MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture=t;rp.colorAttachments[0].loadAction=MTLLoadActionClear;
        rp.colorAttachments[0].storeAction=MTLStoreActionStore;rp.colorAttachments[0].clearColor=MTLClearColorMake(4,2,.5,.125);
        auto re=[cb renderCommandEncoderWithDescriptor:rp];CHECK(re);
        if(draw){[re setRenderPipelineState:pso];[re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];}[re endEncoding];
        auto ce=[cb computeCommandEncoder];CHECK(ce);[ce setComputePipelineState:cp];[ce setTexture:t atIndex:0];[ce setBuffer:sample offset:0 atIndex:0];
        [ce dispatchThreads:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];[ce endEncoding];
        auto blit=[cb blitCommandEncoder];[blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(82,70,1)
            toBuffer:read destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:pitch*rows];[blit endEncoding];
        [cb commit];[cb waitUntilCompleted];
        if(cb.error) std::fprintf(stderr,"Metal: %s\n",cb.error.description.UTF8String);CHECK(cb.status==MTLCommandBufferStatusCompleted && !cb.error);
        const uint32_t packed=draw?0x901c0400u:0x70200440u;
        const std::array<float,4> expected=draw?std::array<float,4>{2,.5,8,1}:std::array<float,4>{4,2,.5,1};
        auto b=static_cast<const uint8_t *>(read.contents);
        for(unsigned y=0;y<rows;++y) {
            for(unsigned x=0;x<82;++x){uint32_t v;std::memcpy(&v,b+y*pitch+x*4,4);CHECK(v==packed);}
            for(unsigned x=82*4;x<pitch;++x) CHECK(b[y*pitch+x]==0xa5);
        }
        for(NSUInteger x=pitch*rows;x<read.length;++x)CHECK(b[x]==0xa5);
        auto out=static_cast<const float *>(sample.contents);
        for(unsigned c=0;c<4;++c)CHECK(out[c]==expected[c]);
        std::printf("PASS native mode=%lu optimized=%u draw=%u packed=%08x sample=(%g,%g,%g,%g) guards\n",(unsigned long)mode,optimized,draw,packed,out[0],out[1],out[2],out[3]);++cases;
    }
    std::printf("PASS %u native Metal pixel references, device=%s; not an A840 pixel test\n",cases,d.name.UTF8String);
} }
