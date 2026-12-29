// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Child { texture2d<float> t [[id(3)]]; sampler s [[id(7)]]; float gain [[id(11)]]; };
struct Material { device Child *p [[id(2)]]; uint tag [[id(9)]]; };
struct Pixel { float4 p [[position]]; float4 color; };
inline float4 position(uint i) {
    return float4(float2((i<<1)&2,i&2)*float2(2,-2)+float2(-1,1),0,1);
}
vertex Pixel gainBase(uint i [[vertex_id]]) { return {position(i),float4(1)}; }
fragment float4 gainColor(Pixel v [[stage_in]]) { return v.color; }
vertex Pixel gainVS(uint i [[vertex_id]],constant Material &m [[buffer(4)]]) {
    return {position(i),m.p->t.sample(m.p->s,float2(0.375f),level(0))*m.p->gain};
}
fragment float4 gainFS(Pixel v [[stage_in]],device Material &m [[buffer(4)]]) {
    return v.color*m.p->t.sample(m.p->s,float2(0.375f))*m.p->gain;
}
kernel void gainCS(constant Material &m [[buffer(4)]],device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]]) {
    out[i]=m.p->t.sample(m.p->s,float2(0.375f),level(0))*m.p->gain;
}
fragment float4 gainOnly(Pixel v [[stage_in]],constant Material &m [[buffer(4)]]) {
    return v.color*m.p->gain;
}
struct Layer { float4 scale [[id(1)]]; array<texture2d<float>,2> t [[id(3)]]; sampler s [[id(8)]]; };
struct Layers { uint tag [[id(1)]]; device const Layer *p [[id(5)]]; };
fragment float4 scaleFS(Pixel v [[stage_in]],constant Layers &m [[buffer(4)]]) {
    return v.color*m.p->t[uint(v.p.x)&1].sample(m.p->s,float2(0.375f))*m.p->scale;
}
kernel void scaleCS(device const Layers &m [[buffer(4)]],device float4 *out [[buffer(0)]],uint i [[thread_position_in_grid]]) {
    out[i]=m.p->t[i&1].sample(m.p->s,float2(0.375f),level(0))*m.p->scale;
}
// One pointer names one complete child. The driver has no reflected
// extent for a second record.
fragment float4 extraRow(Pixel v [[stage_in]],constant Material &m [[buffer(4)]]) {
    return v.color*m.p[1].gain;
}
kernel void writeGain(constant Material &m [[buffer(4)]],uint i [[thread_position_in_grid]]) {
    m.p->gain=float(i);
}
