// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;
struct Out { float4 position [[position]]; float4 color; };
vertex Out vertexMain(uint id [[vertex_id]]) {
    const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};
    Out o; o.position=float4(p[id],0,1);o.color=float4(2.0f,0.5f,8.0f,0.25f);return o;
}
fragment float4 fragmentMain(Out in [[stage_in]]) { return in.color; }
kernel void sampleMain(texture2d<float, access::sample> t [[texture(0)]],
                       device float4 *output [[buffer(0)]],uint id [[thread_position_in_grid]]) {
    constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::nearest);
    output[id]=t.sample(s,float2(0.5f));
}
