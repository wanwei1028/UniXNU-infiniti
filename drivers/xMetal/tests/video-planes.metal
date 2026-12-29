// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

kernel void planePair(texture2d<float> y [[texture(0)]], texture2d<float> uv [[texture(1)]],
                      sampler nearest [[sampler(0)]], device float4 *out [[buffer(0)]],
                      uint tid [[thread_position_in_grid]])
{
    const float2 at = float2(tid);
    out[tid] = float4(y.sample(nearest, at).r, uv.sample(nearest, at).rg, 1.0f);
}

kernel void planeTriplet(texture2d<float> y [[texture(0)]], texture2d<float> cb [[texture(1)]],
                         texture2d<float> cr [[texture(2)]], sampler nearest [[sampler(0)]],
                         device float4 *out [[buffer(0)]], uint tid [[thread_position_in_grid]])
{
    const float2 at = float2(tid);
    out[tid] = float4(y.sample(nearest,at).r,cb.sample(nearest,at).r,cr.sample(nearest,at).r,1.0f);
}

kernel void combined420(texture2d<float> image [[texture(0)]], sampler point [[sampler(0)]],
                        device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]])
{
    const float2 uv = (float2(i%16,i/16)+0.5f)/float2(360,784);
    out[i]=image.sample(point,uv);
}

kernel void combined444(texture2d<float> image [[texture(0)]], sampler point [[sampler(0)]],
                        sampler linear [[sampler(1)]], device float4 *out [[buffer(0)]],
                        uint i [[thread_position_in_grid]])
{
    const uint width=image.get_width(),height=image.get_height();
    if (i>=width*height) return;
    const float2 size=float2(width,height), pixel=float2(i%width,i/width);
    out[2*i]=image.sample(point,(pixel+0.5f)/size);
    out[2*i+1]=image.sample(linear,(pixel+0.75f)/size);
}

struct VideoVertex { float4 position [[position]]; float2 uv; };

vertex VideoVertex videoTriangle(uint i [[vertex_id]])
{
    const float2 uv = float2((i << 1) & 2, i & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
}

fragment half4 videoToBGRA(VideoVertex in [[stage_in]], texture2d<half> image [[texture(0)]],
                          sampler point [[sampler(0)]])
{
    return image.sample(point, in.uv);
}

fragment half4 videoPlanesToBGRA(VideoVertex in [[stage_in]], texture2d<half> y [[texture(0)]],
                                texture2d<half> uv [[texture(1)]], sampler point [[sampler(0)]])
{
    const half luma = y.sample(point, in.uv).r;
    const half2 chroma = uv.sample(point, in.uv).rg - 0.5h;
    return half4(luma + 1.402h * chroma.y, luma - dot(chroma, half2(0.344h, 0.714h)),
                 luma + 1.772h * chroma.x, 1.0h);
}
