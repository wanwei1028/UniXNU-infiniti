// SPDX-License-Identifier: BSD-2-Clause-Patent
// Only the real SDK device is used by this executable.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)

namespace {
const MTLSamplerAddressMode modes[]={MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeRepeat,
                                     MTLSamplerAddressModeMirrorRepeat};

int address(int i, MTLSamplerAddressMode mode)
{
    if (mode==MTLSamplerAddressModeClampToEdge) return i<0?0:i>3?3:i;
    if (mode==MTLSamplerAddressModeRepeat) return (i+8)%4;
    CHECK(mode==MTLSamplerAddressModeMirrorRepeat);
    int phase=(i+8)%8;
    return phase<4?phase:7-phase;
}

using Image=std::array<uint8_t,64>;

float reference(const Image &image, int x, int y, unsigned c, MTLSamplerAddressMode s,
                MTLSamplerAddressMode t, bool linear)
{
    auto texel=[&](int a,int b) {
        return float(image[16*address(b,t)+4*address(a,s)+c])/255.0f;
    };
    if (!linear) return texel(x,y);
    return (9*texel(x,y)+3*texel(x+1,y)+3*texel(x,y+1)+texel(x+1,y+1))/16.0f;
}

void run(NSString *path)
{
    auto device=MTLCreateSystemDefaultDevice();
    NSError *error=nil;
    auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    auto f=[lib newFunctionWithName:@"samplerGrid"];
    auto state=[device newComputePipelineStateWithFunction:f error:&error];
    CHECK(state && !error);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              width:4 height:4 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto texture=[device newTextureWithDescriptor:td];
    auto output=[device newBufferWithLength:288*4*sizeof(float) options:MTLResourceStorageModeShared];
    auto queue=[device newCommandQueue];
    CHECK(texture && output && queue);
    Image pixels;
    for (size_t i=0;i<pixels.size();++i) pixels[i]=uint8_t((i*173+i*i*3+23)&255);
    [texture replaceRegion:MTLRegionMake2D(0,0,4,4) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:16];
    float maxError=0;
    unsigned count=0;
    for (auto s:modes) for (auto t:modes) for (auto r:modes)
    for (unsigned mode=0;mode<4;++mode) @autoreleasepool {
        auto d=[MTLSamplerDescriptor new];
        d.minFilter=(mode&1)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        d.magFilter=(mode&2)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        d.sAddressMode=s;
        d.tAddressMode=t;
        d.rAddressMode=r;
        d.label=@"reference";
        auto sampler=[device newSamplerStateWithDescriptor:d];
        d.label=@"changed";
        d.sAddressMode=MTLSamplerAddressModeClampToZero;
        CHECK(sampler && sampler.device==device && [sampler.label isEqualToString:@"reference"]);
        auto command=[queue commandBuffer];
        auto encoder=[command computeCommandEncoder];
        CHECK(command && encoder);
        [encoder setComputePipelineState:state];
        [encoder setTexture:texture atIndex:0];
        [encoder setSamplerState:sampler atIndex:15];
        [encoder setBuffer:output offset:0 atIndex:0];
        [encoder dispatchThreadgroups:MTLSizeMake(9,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        CHECK(command.status==MTLCommandBufferStatusCompleted && !command.error);
        for (int id=0;id<288;++id) {
            const bool linear=mode&(id<144?2:1);
            for (int c=0;c<4;++c) {
                const float expected=reference(pixels,id%12-4,id/12%12-4,c,s,t,linear);
                const float actual=static_cast<const float *>(output.contents)[id*4+c];
                const float difference=std::fabs(expected-actual);
                if (!(difference<=1.0f/255.0f)) {
                    std::fprintf(stderr,"min/mag=%u slot 15 id=%d c=%d expected=%g got=%g\n",
                                 mode,id,c,expected,actual);
                    std::abort();
                }
                maxError=std::fmax(maxError,difference);
                ++count;
            }
        }
    }
    CHECK(count==108*288*4);
    std::printf("PASS Apple GPU, 108 sampler states, %u RGBA8 channel checks, max error %.8g\n",count,maxError);
}
}
int main(int argc,char **argv)
{
    CHECK(argc==2);
    @autoreleasepool { run(@(argv[1])); }
}
