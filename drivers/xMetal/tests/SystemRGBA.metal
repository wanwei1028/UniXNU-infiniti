// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 pos [[position]]; float2 uv; };

vertex Vertex pixelVS(uint i [[vertex_id]])
{
    float2 uv = float2((i<<1)&2, i&2);
    return {float4(uv*float2(2,-2)+float2(-1,1),0,1),uv};
}

fragment half4 initRGB()
{
    return half4(0.5h,0.25h,0.125h,1.h);
}

// Fractional case: preserve the 0.5 alpha supplied by the clear.
fragment half4 initFractionRGB()
{
    return half4(0.75h,0.25h,0.125h,1.h);
}

// Expected weight is one in both cases. A missing red write or an
// unwanted alpha write changes the second draw.
fragment half4 sampleHalf(Vertex in [[stage_in]], half4 dst [[color(0)]],
                          texture2d<half> image [[texture(0)]], sampler nearest [[sampler(0)]])
{
    return image.sample(nearest,in.uv)*(dst.r*2.h-dst.a);
}

// Premultiplied source-over. The first draw writes red 0.5 while the
// alpha mask preserves 0.5 from the clear. Their sum must be exactly one.
fragment half4 sampleOver(Vertex in [[stage_in]], half4 dst [[color(0)]],
                          texture2d<half> image [[texture(0)]], sampler filter [[sampler(0)]])
{
    return image.sample(filter,in.uv)*(dst.r+dst.a);
}

vertex Vertex centerQuadVS(uint i [[vertex_id]])
{
    float2 uv = float2(i & 1, (i >> 1) & 1);
    return {float4(uv * float2(1, -1) + float2(-0.5, 0.5), 0, 1), uv};
}

// Same-pass stencil + framebuffer-fetch blend: Draw 1 writes RGB=(0.5,0.25,0.125)
// with alpha blocked and stencil=1 inside the center quad. Draw 2 fetches dst,
// returning (dst.r, dst.g, dst.b, dst.r + dst.g - dst.a) with One / OneMinusSourceAlpha.
fragment half4 fetchStencilBlend(half4 dst [[color(0)]])
{
    return half4(dst.r, dst.g, dst.b, dst.r + dst.g - dst.a);
}

fragment uint2 writeRG16Uint(float4 position [[position]])
{
    uint2 p = uint2(position.xy);
    return uint2((p.x << 8) | (p.y + 13u), (p.y << 8) | (p.x + 37u));
}

fragment half4 sampleRG16Uint(float4 position [[position]],
                              texture2d<uint, access::read> src [[texture(0)]])
{
    uint2 v = src.read(uint2(position.xy)).xy;
    uint r = (v.x >> 8) & 255u;
    uint g = (v.y >> 8) & 255u;
    uint b = ((v.x & 255u) ^ (v.y & 255u)) & 255u;
    return half4(half(r) / 255.0h, half(g) / 255.0h, half(b) / 255.0h, 1.0h);
}

fragment half4 bgraInitCenter()
{
    return half4(32.0h / 255.0h, 64.0h / 255.0h, 96.0h / 255.0h, 1.0h);
}

fragment half4 bgraFetchSwap(half4 dst [[color(0)]])
{
    return half4(dst.b, dst.r + (16.0h / 255.0h), dst.g, 1.0h);
}

struct DepthParams {
    float z;
    float pad0;
    float pad1;
    float pad2;
    float4 color;
};

vertex Vertex depthFullVS(uint i [[vertex_id]], constant DepthParams &u [[buffer(0)]])
{
    float2 uv = float2((i << 1) & 2, i & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), u.z, 1.0), uv};
}

vertex Vertex depthCenterVS(uint i [[vertex_id]], constant DepthParams &u [[buffer(0)]])
{
    float2 uv = float2(i & 1, (i >> 1) & 1);
    return {float4(uv * float2(1, -1) + float2(-0.5, 0.5), u.z, 1.0), uv};
}

fragment half4 depthSolidFS(constant DepthParams &u [[buffer(0)]])
{
    return half4(u.color);
}

fragment float4 rgba16UnormCenter()
{
    return float4(0.125f, 0.375f, 0.625f, 0.875f);
}
