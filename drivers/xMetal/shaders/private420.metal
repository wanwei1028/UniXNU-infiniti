// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

// Standalone 420 has no IOSurface matrix/range attachments. Use full-range BT.601.
static inline float luma(float3 rgb) { return dot(rgb,float3(0.299f,0.587f,0.114f)); }

kernel void encode420(texture2d<float,access::read> rgb [[texture(0)]],
                      texture2d<float,access::write> y [[texture(1)]],
                      texture2d<float,access::write> uv [[texture(2)]],
                      uint2 p [[thread_position_in_grid]])
{
    if (p.x>=rgb.get_width()/2 || p.y>=rgb.get_height()/2) return;
    const uint2 i=p*2;
    const float4 a=rgb.read(i), b=rgb.read(i+uint2(1,0));
    const float4 c=rgb.read(i+uint2(0,1)), d=rgb.read(i+1);
    if (a.w>=0 && b.w>=0 && c.w>=0 && d.w>=0) return;
    const float3 r0=saturate(a.xyz), r1=saturate(b.xyz), r2=saturate(c.xyz), r3=saturate(d.xyz);
    if (a.w<0) y.write(float4(luma(r0)),i);
    if (b.w<0) y.write(float4(luma(r1)),i+uint2(1,0));
    if (c.w<0) y.write(float4(luma(r2)),i+uint2(0,1));
    if (d.w<0) y.write(float4(luma(r3)),i+1);
    const float3 avg=(r0+r1+r2+r3)*0.25f;
    const float2 chroma=(avg.br-luma(avg))/float2(1.772f,1.402f)+128.0f/255.0f;
    uv.write(float4(chroma,0,1),p);
}

kernel void decode420(texture2d<float,access::read> y [[texture(0)]],
                      texture2d<float,access::read> uv [[texture(1)]],
                      texture2d<float,access::write> rgb [[texture(2)]],
                      uint2 p [[thread_position_in_grid]])
{
    const uint2 size=uint2(y.get_width(),y.get_height());
    if (p.x>=size.x || p.y>=size.y) return;
    const uint2 i=p>>1;
    const uint2 j=uint2(clamp(int2(i)+int2(p&1u)*2-1,int2(0),int2(size>>1)-1));
    const uint2 a=uint2(uv.read(i).rg*255.0f+0.5f);
    const uint2 b=uint2(uv.read(uint2(j.x,i.y)).rg*255.0f+0.5f);
    const uint2 c=uint2(uv.read(uint2(i.x,j.y)).rg*255.0f+0.5f);
    const uint2 d=uint2(uv.read(j).rg*255.0f+0.5f);
    const int2 chroma=int2((9*a+3*b+3*c+d+8)>>4)*4-512;
    const int base=256*((int(y.read(p).r*255.0f+0.5f)*32768+127)/255);
    const int3 v=base+chroma.x*int3(-8,-2816,14518)+chroma.y*int3(11483,-5850,8)+2048;
    rgb.write(float4(saturate(float3(v>>12)/2048.0f),1.0f),p);
}
