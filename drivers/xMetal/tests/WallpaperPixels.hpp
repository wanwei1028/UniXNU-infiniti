// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <utility>
#include <vector>

namespace wallpaper {
constexpr unsigned width=128, height=64, count=width*height;
constexpr uint32_t untouched=0xa5599aa9;
using Pixels=std::vector<uint32_t>;
enum class Effect { Clouds, Ocean, Mercury };

struct Fixture {
    Effect effect;
    const char *name;
    alignas(16) float uniforms[10][4];
    unsigned slot;
    float step;
};

constexpr Fixture probes[]={
    {Effect::Clouds,"vfx_custom_shader_clouds_kernel_45::fullscreen_frag_clouds_kernel_45",
     {{-0.5,0.25},{0.375},{1,0,0,1},{0.5,0.25},{0.375},{0,1,0,1},
      {0,-0.25},{0.5},{0,0,1,1},{width,height,1}},0,0.25f},
    {Effect::Ocean,"vfx_custom_shader_Ocean_kernel_35::fullscreen_frag_Ocean_kernel_35",
     {{1},{1},{width,height,1,1},{-0.75},{0.75},{0.125},{0.0625},{0.25},{0.75},{0.5}},4,0.125f},
    {Effect::Mercury,"postFragment",{},0,0}
};

inline Fixture nextFrame(Fixture f)
{
    f.uniforms[f.slot][0]+=f.step;
    return f;
}

inline unsigned changedPixels(const Pixels &first,const Pixels &second)
{
    if (first.size()!=count || second.size()!=count) return 0;
    unsigned n=0;
    for (unsigned i=0;i<count;++i) n+=first[i]!=second[i];
    return n;
}

template<class Device> auto mercuryInputs(Device device,unsigned frame)
{
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
            width:width height:height mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageShaderRead;
    auto image=[device newTextureWithDescriptor:d];
    Pixels pixels(count);
    for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x)
        pixels[y*width+x]=0xff000000u | ((frame?192u:64u)<<16) | (4*y<<8) | 2*x;
    [image replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0
              withBytes:pixels.data() bytesPerRow:4*width];
    constexpr unsigned n=64;
    d.textureType=MTLTextureType3D;
    d.width=d.height=d.depth=n;
    auto lut=[device newTextureWithDescriptor:d];
    pixels.resize(n*n*n);
    auto channel=[](unsigned i) { return (i*255+31)/63; };
    for (unsigned z=0;z<n;++z) for (unsigned y=0;y<n;++y) for (unsigned x=0;x<n;++x)
        pixels[(z*n+y)*n+x]=0xff000000u | (channel(x)<<16) | (channel(y)<<8) | channel(z);
    [lut replaceRegion:MTLRegionMake3D(0,0,0,n,n,n) mipmapLevel:0 slice:0 withBytes:pixels.data()
           bytesPerRow:n*4 bytesPerImage:n*n*4];
    return std::make_pair(image,lut);
}

inline float smooth(float t)
{
    t=std::clamp(t,0.f,1.f);
    return t*t*(3-2*t);
}

inline std::array<float,4> expected(const Fixture &p,unsigned i,unsigned frame)
{
    const float u=(i%width+0.5f)/width,v=(i/width+0.5f)/height;
    const float x=2*u-1,y=2*v-1;
    const auto &a=p.uniforms;
    if (p.effect==Effect::Mercury) {
        const float column=std::max(0.f,std::floor((u<0.498f ? u : 0.996f-u)*width));
        return {(frame?192.f:64.f)/255,4.f*(i/width)/255,2*column/255,1};
    }
    if (p.effect==Effect::Ocean) {
        auto ring=[&](float dy,unsigned k) {
            const float r=std::hypot(x*a[2][0]/a[2][1]/1.5f,dy-1.5f);
            const float outer=a[k][0],inner=std::max(0.f,outer-a[7][0]);
            return a[8+k][0]*smooth((outer-r)/a[6][0])*smooth(1+(r-inner)/a[6][0])*
                smooth((dy-a[3][0])/a[5][0])*smooth((a[4][0]-dy)/a[5][0]);
        };
        const float c=ring(-y,0)+ring(y,1);
        return {c,c,c,1};
    }
    std::array<float,4> color{};
    const float aspect=a[9][0]/a[9][1];
    for (unsigned k:{0u,3u,6u}) {
        const float r=std::hypot((x-a[k][0])*aspect*(k?1.f:0.5f),y-a[k][1]);
        const float weight=smooth(1+(a[k+1][0]*(k?aspect:1.f)-r)/0.7f);
        for (unsigned c=0;c<4;++c) color[c]+=weight*a[k+2][c];
    }
    for (auto &v:color) v*=color[3];
    return color;
}

inline bool matches(const Pixels &pixels,const Fixture &p,unsigned frame)
{
    if (pixels.size()!=count) return false;
    unsigned bad=0,maxError=0;
    for (unsigned i=0;i<count;++i) {
        const auto rgba=expected(p,i,frame);
        unsigned error=0;
        for (unsigned c=0;c<4;++c) {
            const int want=std::lround(255*std::clamp(rgba[c],0.f,1.f));
            const int got=(pixels[i]>>(8*c))&255;
            error=std::max(error,unsigned(std::abs(want-got)));
        }
        maxError=std::max(maxError,error);
        // Mercury adds ±0.006 RGB dither before conversion to RGBA8.
        if (error>(p.effect==Effect::Mercury?3u:1u) ||
            (p.effect!=Effect::Clouds && (pixels[i]>>24)!=255)) ++bad;
    }
    printf("reference frame=%u mismatch=%u/%u maxChannelError=%u\n",frame,bad,count,maxError);
    return !bad;
}

template<class Texture> void fill(Texture texture,uint32_t value)
{
    const Pixels pixels(count,value);
    [texture replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0
                 withBytes:pixels.data() bytesPerRow:4*width];
}

template<class Texture> Pixels read(Texture texture)
{
    Pixels pixels(count,untouched);
    [texture getBytes:pixels.data() bytesPerRow:4*width
           fromRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0];
    return pixels;
}

inline unsigned summary(const Pixels &pixels)
{
    const unsigned changed=count-std::count(pixels.begin(),pixels.end(),untouched);
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(pixels.data(),CC_LONG(pixels.size()*sizeof(uint32_t)),hash);
    printf(" pixels=%u changed=%u center=%08x sha256=",count,changed,pixels[count/2+width/2]);
    for (auto b:hash) printf("%02x",b);
    putchar('\n');
    return changed;
}
}
